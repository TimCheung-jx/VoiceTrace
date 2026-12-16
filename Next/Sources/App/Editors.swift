import SwiftUI

struct VTSettings: View {
  @ObservedObject var w: VTWorkspace
  @Environment(\.dismiss) private var dismiss
  @State private var speech = SpeechProfile()
  @State private var text = TextProfile()
  @State private var speechKey = ""
  @State private var textKey = ""
  @State private var shared = true
  @State private var error = ""
  @State private var jsonMode = true
  @State private var liveAnalysis = true
  @State private var finalAnalysis = true
  @State private var operation: Task<Void, Never>?
  @State private var results: [VTServiceCheck: String] = [:]

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("AI 服务设置").font(.title2.weight(.semibold))
      Picker("服务模式", selection: $shared) {
        Text("阿里云百炼 · 单 Key").tag(true)
        Text("独立配置").tag(false)
      }.pickerStyle(.segmented).labelsHidden().disabled(operation != nil)
      Text(shared
        ? "一个百炼 API Key 用于语音识别、纪要、观点图和问答。整理模型为 Qwen-Plus。"
        : "语音由百炼识别，整理和问答使用单独配置的文字服务。")
        .font(.callout).foregroundStyle(.secondary)
      Form {
        Section("阿里云百炼") {
          if w.settings.speech.count > 1 {
            Picker("已存配置", selection: Binding(get: { speech.id }, set: { id in
              if let profile = w.settings.speech.first(where: { $0.id == id }) {
                speech = profile
                speechKey = ""
              }
            })) { ForEach(w.settings.speech) { Text($0.name).tag($0.id) } }
          }
          Picker("地域", selection: $speech.region) {
            Text("北京").tag("cn-beijing")
            Text("新加坡").tag("ap-southeast-1")
          }
          TextField("业务空间 ID", text: $speech.workspace, prompt: Text("Workspace ID"))
          SecureField("API Key", text: $speechKey, prompt: Text("已保存的密钥可留空"))
        }
        if !shared { independentText }
        Section("自动整理") {
          Toggle("录音中每 45 秒检查并整理新内容", isOn: $liveAnalysis)
          Toggle("结束录音后自动整理", isOn: $finalAnalysis)
        }
        Section {
          DisclosureGroup("高级设置") { advanced }
        }
      }.formStyle(.grouped).disabled(operation != nil)
      HStack(spacing: 14) {
        Button("测试连接") { run(test: true) }.disabled(w.locked || operation != nil)
        if operation != nil { ProgressView().controlSize(.small) }
        ForEach(VTServiceCheck.allCases, id: \.self) { item in
          let result = results[item]
          Label(item.rawValue, systemImage: result == nil ? "circle" :
            result == "" ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
            .foregroundStyle(result == nil ? Color.secondary : result == "" ? Color.green : Color.orange)
            .help(result ?? "尚未测试")
        }
      }.font(.callout)
      if let failure = VTServiceCheck.allCases.first(where: { results[$0]?.isEmpty == false }) {
        Text(failure.rawValue + " · " + (results[failure] ?? "")).font(.callout).foregroundStyle(.orange)
      }
      if !error.isEmpty { Text(error).font(.callout).foregroundStyle(.red) }
      Text("测试只验证语音握手，并用虚构内容测试整理和问答，可能产生少量费用。不会开启麦克风或上传真实会议。")
        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      Divider()
      HStack {
        Text("密钥保存在本机钥匙串").font(.caption).foregroundStyle(.secondary)
        Spacer()
        Button("取消") { operation?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
        Button("保存设置") { run(test: false) }.buttonStyle(.borderedProminent)
          .disabled(w.locked || operation != nil)
      }
    }.padding(22).frame(width: 660, height: 680).background(Color(nsColor: .windowBackgroundColor))
      .onAppear {
        speech = w.settings.activeSpeech
        text = w.settings.activeText
        shared = w.settings.sharedBailian == true
        jsonMode = w.jsonMode
        liveAnalysis = w.automatic
        finalAnalysis = w.finalAutomatic
      }
      .onDisappear { operation?.cancel() }
      .onChange(of: speech) { _ in resetResults() }
      .onChange(of: text) { _ in resetResults() }
      .onChange(of: shared) { _ in resetResults() }
      .onChange(of: speechKey) { _ in resetResults() }
      .onChange(of: textKey) { _ in resetResults() }
      .onChange(of: jsonMode) { _ in resetResults() }
  }

  private var independentText: some View {
    Section("整理和问答") {
      Picker("已存配置", selection: Binding(get: { text.id }, set: { id in
        if let profile = w.settings.texts.first(where: { $0.id == id }) {
          text = profile
          textKey = ""
        }
      })) { ForEach(w.settings.texts) { Text($0.name).tag($0.id) } }
      TextField("配置名称", text: $text.name)
      Picker("接口", selection: $text.provider) {
        Text("DeepSeek 官方").tag("deepseek")
        Text("兼容 Chat Completions").tag("compatible")
      }
      TextField("基础地址", text: $text.baseURL)
      TextField("模型", text: $text.model)
      SecureField("独立 API Key", text: $textKey, prompt: Text("已保存的密钥可留空"))
      Toggle("服务支持 JSON 输出模式", isOn: $jsonMode)
    }
  }

  @ViewBuilder private var advanced: some View {
    TextField("语音配置名称", text: $speech.name)
    TextField("实时模型", text: $speech.realtimeModel)
    TextField("会后模型", text: $speech.fileModel)
    Picker("停顿后断句", selection: Binding(
      get: { speech.sentenceSilence ?? 800 }, set: { speech.sentenceSilence = $0 })
    ) {
      Text("快速 · 0.6 秒").tag(600)
      Text("均衡 · 0.8 秒").tag(800)
      Text("长句 · 1.3 秒").tag(1300)
    }
    Toggle("轻声识别（可能增加环境噪音转写）", isOn: Binding(
      get: { speech.quietSpeech ?? false }, set: { speech.quietSpeech = $0 }))
    Button("另存为新配置") {
      speech.id = UUID().uuidString
      speech.name += " 副本"
      speech.legacyScope = nil
      if !shared {
        text.id = UUID().uuidString
        text.name += " 副本"
        text.legacyScope = nil
      }
    }
    Button("保存并用虚构会议验证完整整理") { run(test: false, validate: true) }
      .disabled(w.locked)
    Text("会创建独立的虚构会议并调用整理服务，可能产生费用。").font(.caption)
  }

  private func resetResults() {
    results = [:]
    error = ""
  }
  private func run(test: Bool, validate: Bool = false) {
    resetResults()
    operation = Task { @MainActor in
      defer { operation = nil }
      do {
        let draft = try w.settings.configured(speech: speech, text: text, shared: shared)
        if test {
          await w.checkServices(draft, speechKey: speechKey, textKey: textKey, jsonMode: jsonMode) {
            item, message in results[item] = message
          }
        } else {
          try await w.saveSettings(
            draft, speechKey: speechKey, textKey: textKey, jsonMode: jsonMode,
            automatic: liveAnalysis, finalAutomatic: finalAnalysis)
          dismiss()
          if validate { w.validateWithCloud() }
        }
      } catch { self.error = error.localizedDescription }
    }
  }
}
struct VTTranscriptEditor: View {
  @ObservedObject var w: VTWorkspace
  let row: VTUtterance
  @Environment(\.dismiss) private var dismiss
  @State private var text = ""
  @State private var speaker = ""
  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      Text("修订原文").font(.title2)
      Text("保留修改前版本。改动后，相关整理成果会标记为过期。").font(.callout).foregroundStyle(.secondary)
      TextField("发言人名称；不知道可留空", text: $speaker)
      TextEditor(text: $text).font(.body)
      HStack {
        Spacer()
        Button("取消") { dismiss() }
        Button("保存修订") {
          guard let index = w.document.utterances.firstIndex(where: { $0.id == row.id }) else {
            return
          }
          let old = w.document
          w.document.utterances[index].text = text
          let label = speaker.trimmingCharacters(in: .whitespacesAndNewlines)
          if label.isEmpty {
            w.document.utterances[index].speakerID = nil
          } else {
            let id = w.document.speakers.first { $0.name == label }?.id ?? UUID().uuidString
            if !w.document.speakers.contains(where: { $0.id == id }) {
              w.document.speakers.append(VTSpeaker(id: id, name: label))
            }
            w.document.utterances[index].speakerID = id
          }
          w.document.invalidate()
          if w.save(reason: "逐字稿人工纠错") { dismiss() } else { w.document = old }
        }.buttonStyle(.borderedProminent).disabled(
          text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }.padding(25).frame(width: 600, height: 440).onAppear {
      text = row.text
      speaker = row.speakerID == nil ? "" : w.document.speaker(row.speakerID)
    }
  }
}
struct VTNodeEditor: View {
  @ObservedObject var w: VTWorkspace
  let node: VTNode
  @Environment(\.dismiss) private var dismiss
  @State private var title = ""
  @State private var text = ""
  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      Text("修订观点节点").font(.title2)
      Text("保存前备份，观点图会被人工保护；您可在导出菜单解除保护。").font(.callout).foregroundStyle(.secondary)
      TextField("标题", text: $title)
      TextEditor(text: $text)
      HStack {
        Spacer()
        Button("取消") { dismiss() }
        Button("保存并保护") {
          guard let i = w.document.analysis.graph.nodes.firstIndex(where: { $0.id == node.id })
          else { return }
          w.document.analysis.graph.nodes[i].title = title
          w.document.analysis.graph.nodes[i].detail = text
          w.document.protected.insert("graph")
          if w.save(reason: "观点图人工修订") { dismiss() }
        }.buttonStyle(.borderedProminent).disabled(title.isEmpty || text.isEmpty)
      }
    }.padding(25).frame(width: 600, height: 440).onAppear {
      title = node.title
      text = node.detail
    }
  }
}
struct VTHistoryView: View {
  @ObservedObject var w: VTWorkspace
  @Environment(\.dismiss) private var dismiss
  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      Text("修订历史").font(.title2)
      Text("恢复文字、图形及任务时，仍保留现有录音文件和当前版本备份。").foregroundStyle(.secondary)
      List {
        ForEach(w.history, id: \.0) { row in
          DisclosureGroup(row.1) {
            Text(row.2.created, style: .date)
            Text(row.2.plain(.minutes)).font(.callout).lineLimit(8)
            Button("恢复此版本") {
              guard w.flushNotes() else { return }
              let current = w.document
              w.document = row.2
              w.document.audio = current.audio
              w.document.pendingGaps = current.pendingGaps
              w.document.trashed = current.trashed
              w.document.capture = current.capture
              w.document.cache = current.cache
              w.document.invalidate()
              if w.save(reason: "恢复历史前版本") { dismiss() } else { w.document = current }
            }
          }
        }
      }
      HStack {
        Spacer()
        Button("完成") { dismiss() }
      }
    }.padding(25).frame(width: 700, height: 540)
  }
}
struct VTAskView: View {
  @ObservedObject var w: VTWorkspace
  @Environment(\.dismiss) private var dismiss
  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack {
        VTVoiceRing(level: 0, activity: w.asking ? .thinking : .ready)
          .frame(width: 54, height: 54)
        Text("AI 会议问答").font(.title2)
        Spacer()
        Button("关闭") {
          w.cancelQuestion()
          dismiss()
        }
      }
      Text("依据本次会议原文回答；长会议最多发送3万字符片段，请核对来源。问题和回答保留在本次会议的对话中。")
        .font(.caption).foregroundStyle(.secondary)
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 18) {
            if (w.document.conversation ?? []).isEmpty {
              Text("输入问题，或选择下方快捷问题。").foregroundStyle(.secondary)
            }
            ForEach(w.document.conversation ?? []) { turn in
              VStack(alignment: .leading, spacing: 12) {
                HStack {
                  Spacer(minLength: 60)
                  Text(turn.question).textSelection(.enabled).padding(13).background(
                    VTStyle.accent.opacity(0.09)
                  ).clipShape(RoundedRectangle(cornerRadius: 12))
                }
                HStack(alignment: .top) {
                  VStack(alignment: .leading, spacing: 7) {
                    Text("声迹 AI").font(.caption.weight(.semibold)).foregroundStyle(VTStyle.accent)
                    if turn.phase == .waiting {
                      HStack {
                        ProgressView().controlSize(.small)
                        Text("正在回复…")
                      }.font(.callout).foregroundStyle(.secondary)
                    } else {
                      let answer = turn.readableAnswer
                      Text(
                        (try? AttributedString(
                          markdown: answer.isEmpty ? "本次请求已取消，可重新提问。" : answer,
                          options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
                          ?? AttributedString(answer)
                      )
                      .font(.system(size: 14)).lineSpacing(6).textSelection(.enabled)
                      if turn.phase == .failed || turn.phase == .cancelled {
                        Button("重新填入问题") { w.question = turn.question }
                      }
                    }
                  }.padding(13).frame(maxWidth: .infinity, alignment: .leading).background(
                    VTStyle.soft
                  ).clipShape(RoundedRectangle(cornerRadius: 12))
                  Spacer(minLength: 25)
                }
              }.id(turn.id)
            }
            Color.clear.frame(height: 1).id("chat-latest")
          }.padding(.vertical, 6)
        }
        .onChange(of: w.document.conversation) { _ in
          DispatchQueue.main.async { proxy.scrollTo("chat-latest", anchor: .bottom) }
        }
        .onAppear { DispatchQueue.main.async { proxy.scrollTo("chat-latest", anchor: .bottom) } }
      }
      TextField("输入问题，按回车或点击提问", text: $w.question).textFieldStyle(.roundedBorder).onSubmit {
        Task { await w.ask() }
      }
      HStack {
        ForEach(["本次会议有哪些决定？", "主要分歧是什么？", "接下来需要做什么？"], id: \.self) { prompt in
          Button(prompt) { w.question = prompt }
        }
      }.font(.caption)
      HStack {
        if !(w.document.conversation ?? []).isEmpty {
          Button("导出对话 PDF") {
            VTExporter.exportPDF(
              title: w.document.title + "-AI问答", text: w.document.conversationText)
          }
        }
        Spacer()
        if w.asking { Button("取消请求") { w.cancelQuestion() } }
        Button("提问") { Task { await w.ask() } }.buttonStyle(.borderedProminent).disabled(
          w.asking || w.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || w.document.utterances.isEmpty)
      }
    }.padding(24).frame(width: 720, height: 620).background(Color(nsColor: .windowBackgroundColor))
      .tint(VTStyle.accent)
  }
}
