import SwiftUI

private struct ServiceOption: Decodable, Identifiable {
    let id: String, name: String
}
private struct PhoneService: Decodable, Identifiable {
    let id: String, name: String, base: String, model: String
    let configured: Bool, builtin: Bool
    let chat: Bool?
    let models: [ServiceOption]?
    let voices: [ServiceOption]?
    let default_voice: String?, response_format: String?, path: String?
}
private struct ServiceAssignment: Identifiable, Decodable {
    var id: String { task }
    let task: String, name: String, provider_name: String, model_name: String
    let chosen_provider: String?, chosen_model: String?
}
private struct TextRegistry: Decodable {
    let providers: [PhoneService], tasks: [ServiceAssignment], default_provider: String
    var chat: [PhoneService] { providers.filter { $0.chat == true } }
}
private struct AudioRegistry: Decodable {
    let providers: [PhoneService], active: String
}
private struct ServiceEditorRequest: Identifiable {
    let id = UUID()
    let speech: Bool
    var current: PhoneService?
    var route: String { speech ? "speech-providers" : "providers" }
}

private struct AssignmentLabel: View {
    let assignment: ServiceAssignment
    private var explicit: Bool { assignment.chosen_provider != nil || assignment.chosen_model != nil }

    var body: some View {
        HStack(spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    Text(assignment.name).fixedSize()
                    Spacer(minLength: 0)
                    value(.trailing).fixedSize()
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(assignment.name)
                    value(.leading)
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Image(systemName: "chevron.up.chevron.down")
                .font(.footnote.weight(.medium)).foregroundStyle(ReaderPalette.ink)
                .accessibilityHidden(true)
        }
        .multilineTextAlignment(.leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint(explicit ? "更换模型" : "跟随默认，点按更换模型")
    }

    private func value(_ alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 2) {
            Text(assignment.model_name)
                .font(.subheadline).foregroundStyle(explicit ? ReaderPalette.ink : ReaderPalette.secondary)
            if explicit { Text(assignment.provider_name).font(.footnote).foregroundStyle(.secondary) }
        }
    }
}

struct MobileServiceSettings: View {
    @EnvironmentObject private var speech: SpeechPlayer
    @ObservedObject private var jobs = ReaderJobs.shared
    @State private var text: TextRegistry?
    @State private var audio: AudioRegistry?
    @State private var editor: ServiceEditorRequest?
    @State private var error: String?
    @State private var saving = false
    private var running: Bool { jobs.activeCount > 0 || jobs.waitingCount > 0 }
    var body: some View {
        Form {
            if let text, let audio {
                Section("默认服务") {
                    Picker(selection: Binding(get: { text.default_provider }, set: { value in
                        commit("providers/tasks", ["default_provider":value])
                    })) {
                        ForEach(text.chat) { Text($0.name).tag($0.id) }
                    } label: { Label("文本", systemImage: "text.alignleft") }
                    Picker(selection: Binding(get: { audio.active }, set: { value in
                        commit("speech-providers/active", ["provider":value], voice: true)
                    })) {
                        ForEach(audio.providers) { Text($0.name).tag($0.id) }
                    } label: { Label("语音", systemImage: "waveform") }
                }
                Section {
                    ForEach(text.tasks) { assignment in
                        Menu {
                            Button { choose(assignment, "", "") } label: {
                                if assignment.chosen_provider == nil && assignment.chosen_model == nil {
                                    Label("跟随默认", systemImage: "checkmark")
                                } else { Text("跟随默认") }
                            }
                            ForEach(text.chat) { p in
                                Section(p.name) {
                                    ForEach(p.models ?? []) { model in
                                        Button {
                                            choose(assignment, p.id, model.id)
                                        } label: {
                                            if assignment.chosen_provider == p.id && assignment.chosen_model == model.id {
                                                Label(model.name, systemImage: "checkmark")
                                            } else { Text(model.name) }
                                        }
                                    }
                                }
                            }
                        } label: {
                            AssignmentLabel(assignment: assignment)
                        }.foregroundStyle(.primary)
                    }
                } header: {
                    let defaults = text.tasks.filter { $0.chosen_provider == nil && $0.chosen_model == nil }.count
                    if defaults > 0 {
                        Text("按任务选择 · \(defaults) 项跟随默认")
                    } else {
                        Text("按任务选择")
                    }
                }
                providers(text.chat, audio: false)
                providers(audio.providers, audio: true)
            } else if error == nil { ProgressView() }
            if running { Text("任务完成后可以更换服务。").font(.footnote).foregroundStyle(.secondary) }
            if let error { Text(error).foregroundStyle(.red); Button("重新载入") { Task { await load() } } }
        }
        .readerSettingsSurface()
        .disabled(saving || running)
        .task { await load() }
        .sheet(item: $editor, onDismiss: { Task { await load() } }) { target in
            MobileServiceEditor(request: target)
        }
    }
    private func providers(_ services: [PhoneService], audio: Bool) -> some View {
        Section(audio ? "语音服务" : "文本服务") {
            ForEach(services) { p in
                Button { editor = ServiceEditorRequest(speech: audio, current: p) } label: {
                    LabeledContent {
                        Text(p.configured ? "已配置" : "未填密钥")
                            .font(.subheadline)
                            .foregroundStyle(p.configured ? ReaderPalette.ink : ReaderPalette.secondary)
                    } label: {
                        Text(p.name).foregroundStyle(.primary)
                    }
                }
            }
            Button(audio ? "添加语音服务" : "添加文本服务", systemImage: "plus") { editor = ServiceEditorRequest(speech: audio) }
        }
    }
    private func load() async {
        do {
            let t = try await MobileIntelligence.call("GET","providers")
            let a = try await MobileIntelligence.call("GET","speech-providers")
            text = try JSONDecoder().decode(TextRegistry.self, from: t)
            audio = try JSONDecoder().decode(AudioRegistry.self, from: a)
            error = nil
        } catch { self.error = error.localizedDescription }
    }
    private func choose(_ item: ServiceAssignment, _ provider: String, _ model: String) {
        commit("providers/tasks", ["tasks":[item.task:["provider":provider, "model":model]]])
    }
    private func commit(_ path: String, _ body: [String:Any], voice: Bool = false) {
        guard !saving, !running else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                if voice { speech.stop() }
                _ = try await MobileIntelligence.call("PUT",path,body)
                try await MobileIntelligence.updateServices()
                await load()
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct MobileServiceEditor: View {
    let request: ServiceEditorRequest
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var player: SpeechPlayer
    @State private var name = ""
    @State private var base = ""
    @State private var model = ""
    @State private var options = ""
    @State private var format = "wav"
    @State private var endpoint = "/audio/speech"
    @State private var secret = ""
    @State private var error: String?
    @State private var saving = false
    @State private var confirming = false
    @State private var newID = "p_" + UUID().uuidString.prefix(12).lowercased()
    private var current: PhoneService? { request.current }
    private var builtin: Bool { current?.builtin == true }
    private var id: String { current?.id ?? newID }
    private var path: String { request.route + "/" + id }
    private func entries(_ value: String) -> [String] {
        value.split(whereSeparator: { $0 == "," || $0 == "，" || $0.isWhitespace }).map(String.init)
    }
    var body: some View {
        NavigationStack {
            Form {
                Section("服务") {
                    TextField("名称", text: $name).disabled(builtin)
                    TextField("https://…/v1", text: $base).keyboardType(.URL).disabled(current != nil)
                    TextField("模型代号", text: $model).disabled(builtin)
                    if !builtin {
                        TextField(request.speech ? "音色代号，逗号分隔" : "更多模型，逗号分隔", text: $options, axis: .vertical)
                        if request.speech {
                            TextField("语音接口路径", text: $endpoint)
                            Picker("音频格式", selection: $format) { Text("WAV").tag("wav"); Text("PCM").tag("pcm") }
                        }
                    }
                }
                Section {
                    SecureField(current?.configured == true ? "留空保留现用密钥" : "API 密钥", text: $secret)
                } footer: { Text("密钥只保存在这台设备的钥匙串。") }
                if current != nil && !builtin { Button("删除服务", role: .destructive) { confirming = true } }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .readerSettingsSurface()
            .textInputAutocapitalization(.never).autocorrectionDisabled().disabled(saving)
            .navigationTitle(current?.name ?? (request.speech ? "添加语音服务" : "添加文本服务"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) { Button("保存") { save() }.disabled(saving || (builtin && secret.isEmpty)) }
            }
            .confirmationDialog("删除服务并恢复关联任务的默认设置？", isPresented: $confirming, titleVisibility: .visible) {
                Button("删除", role: .destructive) { save(delete: true) }
            }
            .onAppear {
                guard let p = current else { return }
                name = p.name; base = p.base; model = p.model
                options = (request.speech ? p.voices ?? [] : (p.models ?? []).filter { $0.id != p.model }).map(\.id).joined(separator: ", ")
                format = p.response_format ?? "wav"; endpoint = p.path ?? "/audio/speech"
            }
        }.interactiveDismissDisabled(saving)
    }
    private func save(delete: Bool = false) {
        guard !saving else { return }
        let key = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        saving = true
        Task {
            defer { saving = false }
            do {
                if request.speech { player.stop() }
                if delete {
                    _ = try await MobileIntelligence.call("DELETE",path)
                } else if !builtin {
                    guard let url = URL(string: base), url.scheme == "https", url.host?.isEmpty == false,
                          url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
                        throw ReaderError.message("请填写不含密钥和参数的 HTTPS 地址。")
                    }
                    var body: [String:Any] = ["name":name, "base":base, "model":model]
                    let choices = entries(options)
                    if request.speech {
                        guard let first = choices.first, endpoint.hasPrefix("/"), !endpoint.hasPrefix("//"),
                              !endpoint.contains("?"), !endpoint.contains("#") else { throw ReaderError.message("请核对音色和接口路径。") }
                        body["voices"] = choices.map { v in ["id":v, "name":current?.voices?.first { $0.id == v }?.name ?? v] }
                        body["default_voice"] = current?.default_voice.flatMap { choices.contains($0) ? $0 : nil } ?? first
                        body["path"] = endpoint
                        body["response_format"] = format
                    } else { body["models"] = choices }
                    _ = try await MobileIntelligence.call("PUT",path,body)
                }
                if !delete && !key.isEmpty {
                    _ = try await MobileIntelligence.call("POST","keys",["provider":id,"key":key])
                }
                secret = ""
                try await MobileIntelligence.updateServices()
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
