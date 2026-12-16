import AVFoundation
import AppKit
import SwiftUI

@MainActor final class VTWorkspace: ObservableObject {
  @Published var documents: [VTDocument] = []
  @Published var document = VTDocument()
  @Published var page = "总览"
  @Published var search = ""
  @Published var showTrash = false
  @Published var selectedNode: String?
  @Published var sourceIDs: [String] = []
  @Published var showSettings = false
  @Published var showHistory = false
  @Published var showSpeakers = false
  @Published var showAsk = false
  @Published var asking = false
  @Published var showStartupInfo = false
  @Published var showDrafts = false
  @Published var startupTrace = VTStartupTrace()
  @Published var issue = ""
  @Published var status = "本地资料库"
  @Published var busy = false
  @Published var recording = false
  @Published var preparing = false
  @Published var recordState = "未开始"
  @Published var partial = ""
  @Published var level: Float = 0
  @Published var recognition = VTRecognitionHealth()
  @Published var saved = true
  @Published private var noteSaveTask: Task<Void, Never>?
  var notesPending: Bool { noteSaveTask != nil }
  @Published var settings: SettingsFile
  @Published var automatic = true
  @Published var finalAutomatic = true
  @Published var jsonMode = true
  @Published var filterSpeaker: String? = nil
  @Published var onlyDisputes = false
  @Published var question = ""
  @Published var answer = ""
  let repository: VTRepository?
  let root: URL
  let recorder: VTRecorder
  let credentialReader: (String) async -> String
  private var loop: Task<Void, Never>?
  private var captureGaps: [Range<Double>] = []
  private var capturedFile: VTAudio?
  @Published var repairingID: String?
  var repairWorker: Task<Void, Never>?
  var manualRepairID: String?
  var networkAvailable: Bool?
  private var recoveryMonitor: VTNetworkRecovery?
  var gapRequest: ((Recording, Double) async throws -> [Sentence])?
  /// 测试可替换的等待实现；生产环境按 2/5 秒退避。
  var retryPause: (UInt64) async -> Void = { ns in try? await Task.sleep(nanoseconds: ns) }
  private var generation: Task<Void, Never>?
  private var questionTask: Task<String, Error>?
  private var questionToken = UUID()
  private var activeQuestionID: String?
  private var player: AVAudioPlayer?
  private let diagnosticQueue = DispatchQueue(label: "org.voicetrace.diagnostics", qos: .utility)
  private var selectionEpoch = 0
  private var finalBeforeRepair: String?
  private var finalTask: Task<Void, Never>?
  var lastGenerated = ""
  var history: [(String, String, VTDocument)] = []
  var locked: Bool {
    busy || recording || preparing || (recordState == "正在收尾" || recordState == "正在启动麦克风")
  }
  var visible: [VTDocument] {
    documents.filter {
      $0.trashed == showTrash
        && (search.isEmpty || $0.title.localizedCaseInsensitiveContains(search))
    }.sorted { $0.created > $1.created }
  }
  static var dataRoot: URL {
      ProcessInfo.processInfo.environment["VTNEXT_DATA"].map { URL(fileURLWithPath: $0) }
      ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent(AppIdentity.personal ? "VoiceTrace Next Personal" : "VoiceTrace Next")
  }
  init(
    recorder suppliedRecorder: VTRecorder? = nil,
    credentialReader: ((String) async -> String)? = nil,
    credentialTimeout: UInt64 = 12_000_000_000
  ) {
    self.recorder = suppliedRecorder ?? VTRecorder()
    let read = credentialReader ?? { account in
      await Task.detached(priority: .userInitiated) { Vault.read(account) }.value
    }
    self.credentialReader = { account in
      guard !Task.isCancelled else { return "" }
      // Cancelling a Swift task cannot interrupt SecItemCopyMatching. Stop waiting even if it hangs.
      let result = AsyncStream<String> { continuation in
        let lookup = Task {
          let value = await read(account)
          continuation.yield(value)
          continuation.finish()
        }
        let deadline = Task {
          do { try await Task.sleep(nanoseconds: credentialTimeout) } catch { return }
          continuation.finish()
        }
        continuation.onTermination = { _ in
          lookup.cancel()
          deadline.cancel()
        }
      }
      var iterator = result.makeAsyncIterator()
      return await iterator.next() ?? ""
    }

    let env = ProcessInfo.processInfo.environment
    root = Self.dataRoot
    let defaults = UserDefaults.standard
    if env["VTNEXT_QA"] == "1" {
      settings = SettingsFile.fresh()
    } else if let data = defaults.data(forKey: "profiles"),
      let saved = try? JSONDecoder().decode(SettingsFile.self, from: data), !saved.speech.isEmpty,
      !saved.texts.isEmpty
    {
      settings = saved
    } else if AppIdentity.personal && env["VTNEXT_QA"] != "1" {
      settings =
        UserDefaults(suiteName: "com.tim.tingjian").map { SettingsFile.load($0) }
        ?? SettingsFile.fresh()
    } else {
      settings = SettingsFile.fresh()
    }
    jsonMode = defaults.object(forKey: "jsonMode") as? Bool ?? true
    automatic = defaults.object(forKey: "liveAnalysis") as? Bool ?? true
    finalAutomatic = defaults.object(forKey: "finalAnalysis") as? Bool ?? true
    do { repository = try VTRepository(root: root) } catch {
      repository = nil
      issue = "资料库无法打开，暂勿录音；请检查目录权限和磁盘空间"
    }
    if let files = try? FileManager.default.contentsOfDirectory(
      at: root.appendingPathComponent("diagnostics"),
      includingPropertiesForKeys: [.contentModificationDateKey]),
      let latest = files.filter({
        $0.lastPathComponent.hasPrefix("startup-") && $0.pathExtension == "json"
      }).max(by: {
        ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
          ?? .distantPast)
          < ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            ?? .distantPast)
      }),
      let data = try? Data(contentsOf: latest),
      let trace = try? JSONDecoder().decode(VTStartupTrace.self, from: data)
    {
      startupTrace = trace
    }
    refresh()
    for var doc in documents {
      var changed = false
      for key in doc.analysis.states.keys where doc.analysis.states[key]?.phase == .working {
        doc.analysis.states[key]?.phase = .failed
        doc.analysis.states[key]?.message = "上次整理中断，已有成果保留，可重新整理"
        changed = true
      }
      if var chat = doc.conversation {
        for index in chat.indices where chat[index].phase == .waiting {
          chat[index].phase = .cancelled
          changed = true
        }
        doc.conversation = chat
      }
      if ["录音中", "正在收尾", "正在启动麦克风"].contains(doc.capture) {
        doc.capture = "异常中断，待核对"
        changed = true
      }
      if changed { try? repository?.save(doc) }
    }
    refresh()
    if let first = documents.first(where: { !$0.trashed }) {
      document = first
      recordState = first.capture
    }
    recorder.onGap = { [weak self] start, end in
      if end > start { self?.captureGaps.append(start..<end) }
    }
    recorder.onCaptureFailure = { [weak self] message in self?.issue = message }
    recorder.onState = { [weak self] state in
      guard let self = self else { return }
      self.recordState = state.rawValue
      self.recording = state == .recording
      self.document.capture = state.rawValue
      if state == .starting {
        self.cancelFinalAnalysis()
        self.capturedFile = nil
        self.captureGaps = []
        return
      }
      if state == .paused || state == .ended {
        self.loop?.cancel()
        self.persistStartupTrace(self.recorder.trace)
        if let file = self.capturedFile {
          self.document.pendingGaps?.removeAll { $0.audioID == file.id }
          self.document.queueGaps(self.captureGaps, audio: file, service: self.gapService)
          self.capturedFile = nil
          self.captureGaps = []
          if self.save() {
            self.status = state == .paused ? "已暂停并保存录音" : "录音已保存"
            self.resumeRepairs()
          }
          return
        }
      }
      self.save()
    }
    recorder.onTrace = { [weak self] trace in
      self?.startupTrace = trace
      if trace.events.last?.stage == "first_pcm" || trace.hasFailure {
        self?.persistStartupTrace(trace)
      }
    }
    recorder.onStatus = { [weak self] text in self?.status = text }
    recorder.onHealth = { [weak self] health in self?.recognition = health }
    recorder.onDraft = { [weak self] draft in
      guard let self = self else { return }
      self.document.unfinished =
        (self.document.unfinished ?? []).filter { $0.id != draft.id } + [draft]
      self.partial = ""
      self.save()
    }
    recorder.onLevel = { [weak self] value in self?.level = value }
    recorder.onAudio = { [weak self] audio in
      guard let self else { return }
      self.capturedFile = audio
      self.document.audio.append(audio)
      var provisional = self.captureGaps
      if let tail = self.recorder.unconfirmedTail { provisional.append(tail) }
      self.document.queueGaps(provisional, audio: audio, service: self.gapService)
      self.save()
    }
    recorder.onSentence = { [weak self] sentence, final, segment in
      guard let self = self else { return }
      if final {
        let speakerID: String?
        if sentence.speaker.contains("区分") {
          speakerID = nil
        } else {
          speakerID = self.document.registerVoice(track: segment + "|" + sentence.speaker)
        }
        self.document.utterances.append(
          VTUtterance(
            id: UUID().uuidString, start: sentence.start, end: sentence.end, speakerID: speakerID,
            text: sentence.text))
        self.document.invalidate()
        self.partial = ""
        self.save()
      } else {
        self.partial = sentence.text
      }
    }
    if env["VTNEXT_QA"] != "1" {
      recoveryMonitor = VTNetworkRecovery { [weak self] in self?.networkChanged($0) }
    }
    resumeRepairs()
  }
  func renameSpeaker(_ id: String, name: String) -> Bool {
    guard !locked, saved else { return false }
    let before = document
    do {
      try document.nameSpeaker(id, name: name)
      if save(reason: "统一修改发言人身份") {
        status = "发言人标签已统一更新；重新整理可更新正文中的称呼"
        return true
      }
      document = before
    } catch {
      issue = error.localizedDescription
      document = before
    }
    return false
  }
  func recoverRecordings() {
    guard !locked, flushNotes(), let repository = repository else { return }
    do {
      let items = try VTRecovery.scan(repository: repository)
      var count = 0
      for item in items {
        guard var doc = try repository.load(item.documentID) else { continue }
        let audio = try item.recover()
        if !doc.audio.contains(where: { $0.path == audio.path }) {
          doc.audio.append(audio)
          doc.capture = "异常中断后已恢复"
          try repository.save(doc, reason: "恢复录音前版本")
          count += 1
          if document.id == doc.id { document = doc }
        }
      }
      refresh()
      status = "已恢复 \(count) 段录音；原始PCM保留，尚未上传"
    } catch { issue = "恢复未完成。原始录音保留，请检查磁盘空间和目录权限。" }
  }
  func refresh() {
    do { documents = try repository?.list() ?? [] } catch { issue = "读取会议列表失败，请检查本地资料库" }
  }
  private var isEmptyPlaceholder: Bool {
    document.title == "未命名会议" && document.utterances.isEmpty && document.audio.isEmpty
      && document.notes.isEmpty && !documents.contains { $0.id == document.id }
  }
  func editNotes(_ text: String, for id: String) {
    guard document.id == id, !document.trashed, document.notes != text else { return }
    document.notes = text
    noteSaveTask?.cancel()
    noteSaveTask = Task { [weak self] in
      do { try await Task.sleep(nanoseconds: 750_000_000) } catch { return }
      guard !Task.isCancelled, self?.document.id == id else { return }
      self?.save()
    }
  }

  @discardableResult func flushNotes() -> Bool {
    notesPending ? save() : saved
  }

  @discardableResult func save(reason: String? = nil) -> Bool {
    if let task = noteSaveTask {
      noteSaveTask = nil
      task.cancel()
    }
    if isEmptyPlaceholder { return true }
    guard let repository = repository else {
      saved = false
      return false
    }
    do {
      try repository.save(document, reason: reason)
      saved = true
      documents.removeAll { $0.id == document.id }
      documents.append(document)
      return true
    } catch {
      saved = false
      issue = "本地保存失败。窗口中内容仍保留，请导出备份，暂勿退出。"
      return false
    }
  }
  @discardableResult func create() -> Bool {
    guard !locked, flushNotes() else { return false }
    resetTransient()
    document = VTDocument()
    let f = DateFormatter()
    f.dateFormat = "MM月dd日 HH:mm"
    document.title = "会议 " + f.string(from: Date())
    page = "原文"
    sourceIDs = []
    selectedNode = nil
    recordState = "未开始"
    selectionEpoch += 1
    return save()
  }
  func open(_ item: VTDocument) {
    guard !locked, flushNotes() else { return }
    resetTransient()
    if item.id != document.id { document = item }
    page = "总览"
    selectedNode = nil
    filterSpeaker = nil
    onlyDisputes = false
    sourceIDs = []
    recordState = document.capture
    selectionEpoch += 1
    answer = ""
    lastGenerated = ""
  }
  private func cancelFinalAnalysis() {
    finalTask?.cancel()
    finalTask = nil
    finalBeforeRepair = nil
  }
  private func resetTransient() {
    cancelFinalAnalysis()
    cancelQuestion()
    player?.stop()
    partial = ""
    level = 0
    recognition = VTRecognitionHealth()
    question = ""
    answer = ""
    sourceIDs = []
    selectedNode = nil
    filterSpeaker = nil
    onlyDisputes = false
    lastGenerated = ""
  }
  func renameMeeting(_ id: String, title: String) {
    guard saved, let repository = repository else { return }
    let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty, clean.count <= 160 else {
      issue = "会议名称应为1至160字"
      return
    }
    // 当前会议可能仍在接收转写，直接修改最新文档，避免用列表快照覆盖新内容。
    if document.id == id {
      guard !document.trashed, document.title != clean else { return }
      let previous = document.title
      document.title = clean
      if save(reason: "重命名会议") {
        status = "会议已重命名"
      } else {
        document.title = previous
      }
      return
    }
    guard !locked, var item = documents.first(where: { $0.id == id }) else { return }
    item.title = clean
    do {
      try repository.save(item, reason: "重命名会议")
      refresh()
      status = "会议已重命名"
    } catch { issue = "重命名未能保存，请重试" }
  }
  func select(_ node: VTNode) {
    selectedNode = node.id
    sourceIDs = node.sourceIDs
  }
  func reveal(_ ids: [String]) { sourceIDs = ids }
  func play(_ row: VTUtterance) {
    guard
      let audio = document.audio.last(where: {
        $0.offset <= row.start && row.start < $0.offset + $0.duration
      })
    else {
      status = "此片段未关联录音；可查看原文"
      return
    }
    do {
      player = try AVAudioPlayer(contentsOf: URL(fileURLWithPath: audio.path))
      player?.currentTime = max(0, row.start - audio.offset)
      player?.play()
    } catch { issue = "无法播放录音，请检查文件位置" }
  }
  func toggleTask(_ id: String) {
    let old = document
    document.completed.formSymmetricDifference([id])
    if !save() { document = old }
  }
  func moveToTrash(_ ids: Set<String>, restore: Bool = false) {
    guard !locked, flushNotes() else { return }
    do {
      for item in documents where ids.contains(item.id) {
        var next = item
        next.trashed = !restore
        try repository?.save(next, reason: restore ? "恢复会议" : "移入最近删除")
        if document.id == next.id { document = next }
      }
      refresh()
    } catch { issue = "部分会议未能保存，请检查列表后重试" }
  }
  func start() async {
    guard !locked, saved, !document.trashed, repository != nil else { return }
    if isEmptyPlaceholder {
      let writingNotes = page == "笔记"
      guard create() else { return }
      if writingNotes { page = "笔记" }
    }
    preparing = true
    defer { preparing = false }
    player?.stop()
    partial = ""
    do {
      let folder = try repository!.audioFolder(document.id)
      let account = settings.activeSpeech.keyAccount
      let loader = credentialReader
      try await recorder.start(
        folder: folder, offset: document.recordedDuration,
        profile: settings.activeSpeech, keyProvider: { await loader(account) })
      if page != "笔记" { page = "原文" }
      loop?.cancel()
      loop = Task {
        while !Task.isCancelled {
          try? await Task.sleep(nanoseconds: 45_000_000_000)
          if !Task.isCancelled, self.automatic, self.recording, !self.busy,
            self.lastGenerated != self.document.revision
          {
            self.generate()
          }
        }
      }
    } catch { issue = error.localizedDescription }
  }
  func stop(pause: Bool = false) {
    if !pause && recordState == "已暂停" {
      guard !document.trashed, saved else { return }
      recordState = "已结束"
      document.capture = recordState
      guard save() else { return }
      status = "会议已结束"
    } else {
      guard recording else { return }
      do {
        try recorder.stop(pause: pause)
        loop?.cancel()
        if recordState == "正在收尾" { status = "正在收尾，等待最后文字…" }
      } catch {
        issue = "录音保存失败，请保留应用并检查磁盘空间"
        return
      }
    }
    if !pause && finalAutomatic { scheduleFinalAnalysis() }
  }

  private var hasQueuedRepairs: Bool {
    document.pendingGaps?.contains { $0.service == gapService && $0.retry == nil } == true
  }

  func repairProgressed() {
    guard let earlier = finalBeforeRepair, !hasQueuedRepairs, recordState == "已结束",
          finalAutomatic, document.revision != earlier else { return }
    finalBeforeRepair = nil
    scheduleFinalAnalysis()
  }

  private func scheduleFinalAnalysis() {
    finalTask?.cancel()
    let id = document.id
    let epoch = selectionEpoch
    finalTask = Task {
      while !Task.isCancelled && self.document.id == id && self.selectionEpoch == epoch && !self.recording {
        let waitingHere = self.repairWorker != nil &&
          (self.repairingID == id || self.repairingID == nil) && self.hasQueuedRepairs
        if !self.busy && !waitingHere && self.recordState == "已结束" {
          guard self.saved, !self.document.trashed, self.finalAutomatic else { return }
          self.finalBeforeRepair = self.document.pendingGaps?.isEmpty == false ? self.document.revision : nil
          self.generate()
          return
        }
        guard self.recordState == "正在收尾" || self.recordState == "已结束" else { return }
        try? await Task.sleep(nanoseconds: 300_000_000)
      }
    }
  }
  func generate(sections: Set<VTSection> = Set(VTSection.allCases)) {
    guard !busy, !document.utterances.isEmpty, saved else { return }
    let text = settings.meetingText
    let account = settings.meetingAccount
    let config = settings.analysisConfig(jsonMode: jsonMode)
    busy = true
    status = "正在读取整理服务凭据…"
    generation = Task {
      let key = await self.credentialReader(account)
      self.busy = false
      guard !Task.isCancelled else {
        self.status = "已取消整理"
        return
      }
      guard !key.isEmpty else {
        self.status = "未能读取整理服务密钥，请检查设置和钥匙串权限"
        if !self.recording {
          self.issue = self.status
          self.showSettings = true
        }
        return
      }
      self.analyze(sections: sections, model: text.model, scope: text.id + text.model + text.baseURL) {
        doc in
        try await VTModelClient.request(
          document: doc, config: config, key: key,
          transport: VTModelClient.send)
      }
    }
  }
  // 与真实服务和模拟服务共用的处理入口。
  func analyze(
    sections: Set<VTSection>, model: String, scope: String,
    call: @escaping (VTDocument) async throws -> String
  ) {
    guard !busy, !document.utterances.isEmpty, saved else { return }
    let snapshot = document
    let old = snapshot.analysis
    let id = snapshot.id
    busy = true
    status = "正在按原文整理…"
    for section in sections where !document.protected.contains(section.rawValue) {
      document.analysis.states[section.rawValue] = VTArtifactState(
        phase: .working, message: "", updated: nil, revision: snapshot.revision)
    }
    guard save(reason: "整理前自动备份") else {
      busy = false
      return
    }
    generation = Task {
      do {
        let chunks = try VTAnalyzer.chunks(snapshot)
        var parts: [VTAnalysis] = []
        for (index, chunk) in chunks.enumerated() {
          try Task.checkCancellation()
          self.status = "整理片段 \(index+1)/\(chunks.count)"
          let fingerprint = vtID("schema1|" + scope + "|" + (try VTAnalyzer.source(chunk)))
          if let cached = self.document.cache[fingerprint],
            sections.allSatisfy({ cached.states[$0.rawValue]?.phase == .ready })
          {
            parts.append(cached)
            continue
          }
          let parsed = try await self.analyzeChunk(
            chunk, sections: sections, model: model, depth: 0, call: call)
          parts.append(parsed)
          self.document.cache[fingerprint] = parsed
          if self.document.cache.count > 128 {
            for key in self.document.cache.keys.sorted().prefix(self.document.cache.count - 64) {
              self.document.cache.removeValue(forKey: key)
            }
          }
        }
        try Task.checkCancellation()
        guard self.document.id == id else { return }
        let merged = VTAnalyzer.merge(parts, document: snapshot, previous: old)
        for section in sections where !self.document.protected.contains(section.rawValue) {
          switch section {
          case .minutes: self.document.analysis.minutes = merged.minutes
          case .graph: self.document.analysis.graph = merged.graph
          case .disputes: self.document.analysis.disputes = merged.disputes
          case .tasks: self.document.analysis.tasks = merged.tasks
          case .chapters: self.document.analysis.chapters = merged.chapters
          }
          self.document.analysis.states[section.rawValue] = merged.states[section.rawValue]
        }
        self.document.analysis.model = model
        self.document.analysis.revision = snapshot.revision
        if self.document.revision != snapshot.revision { self.document.invalidate() }
        self.lastGenerated = snapshot.revision
        let failures = sections.filter {
          self.document.analysis.states[$0.rawValue]?.phase == .failed
        }
        self.status = failures.isEmpty ? "整理已保存 · 点击节点核对原文" : "部分成果未完成，请查看对应错误并重试"
        self.save()
      } catch {
        for section in sections where !self.document.protected.contains(section.rawValue) {
          self.document.analysis.states[section.rawValue] = VTArtifactState(
            phase: .failed,
            message: self.failureMessage(error, subject: "整理"),
            updated: Date(), revision: snapshot.revision)
        }
        self.status = "整理未完成；录音不受影响"
        self.save()
      }
      self.busy = false
    }
  }
  /// 网络抖动与限流不应该让整份纪要直接失败：退避重试两次后再报错。
  private func callWithRetry(
    _ chunk: VTDocument, call: @escaping (VTDocument) async throws -> String
  ) async throws -> String {
    try await retryTransient { try await call(chunk) }
  }
  private func retryTransient<T>(_ operation: () async throws -> T) async throws -> T {
    var attempt = 0
    while true {
      do { return try await operation() } catch {
        try Task.checkCancellation()
        guard Self.isTransient(error), attempt < 2 else { throw error }
        attempt += 1
        status = "网络不稳定，\(attempt == 1 ? 2 : 5) 秒后重试…"
        await retryPause(attempt == 1 ? 2_000_000_000 : 5_000_000_000)
        try Task.checkCancellation()
      }
    }
  }
  static func isTransient(_ error: Error) -> Bool {
    if case VTError.transient = error { return true }
    let ns = error as NSError
    guard ns.domain == NSURLErrorDomain else { return false }
    return [
      NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet,
      NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed,
      NSURLErrorSecureConnectionFailed, NSURLErrorResourceUnavailable,
    ].contains(ns.code)
  }
  private func failureMessage(_ error: Error, subject: String) -> String {
    if let vt = error as? VTError { return vt.localizedDescription }
    let ns = error as NSError
    guard ns.domain == NSURLErrorDomain else {
      return "网络请求未完成；已有内容保留，请检查连接后重试"
    }
    switch ns.code {
    case NSURLErrorTimedOut:
      return "\(subject)请求超时，网络或代理可能较慢；已自动重试，原有内容已保留"
    case NSURLErrorSecureConnectionFailed:
      return "与服务的加密连接失败，网络或代理可能不稳定；已自动重试"
    case NSURLErrorNotConnectedToInternet:
      return "网络已断开；已自动重试，恢复后可重试"
    case NSURLErrorNetworkConnectionLost:
      return "网络连接中断；已自动重试，请稍后再试"
    default:
      return "网络请求未完成；已自动重试，原有内容已保留"
    }
  }
  /// 输出被截断时自动对半拆分重试；单次失败不应拖垮整份纪要。
  private func analyzeChunk(
    _ chunk: VTDocument, sections: Set<VTSection>, model: String, depth: Int,
    call: @escaping (VTDocument) async throws -> String
  ) async throws -> VTAnalysis {
    let fragment: String
    if chunk.utterances.count == 1, let row = chunk.utterances.first,
      let original = document.utterances.first(where: { $0.id == row.id }), original.text != row.text
    {
      fragment = vtID(row.text)
    } else {
      fragment = ""
    }
    do {
      let parsed: VTAnalysis
      do {
        let raw = try await callWithRetry(chunk, call: call)
        try Task.checkCancellation()
        parsed = try VTAnalyzer.ingest(raw, document: chunk, model: model, fragment: fragment)
      } catch VTError.invalidOutput {
        try Task.checkCancellation()
        status = "整理结果为空或格式不完整，正在重试…"
        let retry = try await callWithRetry(chunk, call: call)
        try Task.checkCancellation()
        return try VTAnalyzer.ingest(retry, document: chunk, model: model, fragment: fragment)
      }
      let failed = Set(sections.filter { parsed.states[$0.rawValue]?.phase == .failed })
      guard !failed.isEmpty else { return parsed }
      status = "部分结果正在重新校验…"
      do {
        let retry = try await callWithRetry(chunk, call: call)
        try Task.checkCancellation()
        return try VTAnalyzer.ingest(
          retry, document: chunk, previous: parsed, model: model, sections: failed, fragment: fragment)
      } catch {
        try Task.checkCancellation()
        // 重试失败也保留首轮通过校验的纪要、观点图等成果。
        guard failed != sections else { throw error }
        return parsed
      }
    } catch VTError.truncated {
      guard depth < 4 else { throw VTError.truncated }
      let (left, right) = try VTAnalyzer.bisect(chunk)
      status = "片段超过模型容量，正在拆分重试…"
      let first = try await analyzeChunk(
        left, sections: sections, model: model, depth: depth + 1, call: call)
      try Task.checkCancellation()
      let second = try await analyzeChunk(
        right, sections: sections, model: model, depth: depth + 1, call: call)
      return VTAnalyzer.merge([first, second], document: chunk, previous: VTAnalysis())
    }
  }
  func cancel() {
    cancelFinalAnalysis()
    generation?.cancel()
    status = "正在取消整理…"
  }
  func validateWithCloud() {
    guard !locked, flushNotes() else { return }
    resetTransient()
    document = VTFixture.source()
    document.title = "云端链路验收 · 虚构资料"
    page = "观点图"
    selectedNode = nil
    sourceIDs = []
    if save() { generate() }
  }
  func loadFixture(_ response: URL) {
    guard !locked, flushNotes() else { return }
    resetTransient()
    document = VTFixture.source()
    selectedNode = nil
    filterSpeaker = nil
    onlyDisputes = false
    sourceIDs = []
    page = "观点图"
    save()
    analyze(sections: Set(VTSection.allCases), model: "虚构响应 · 模拟验收", scope: "fictional") { doc in
      let raw = try String(contentsOf: response, encoding: .utf8)
      return try await VTModelClient.request(
        document: doc,
        config: VTModelConfig(
          baseURL: "https://example.invalid", model: "fictional", jsonMode: true),
        key: "fictional-only", transport: { _ in (try VTFixture.envelope(raw), 200) })
    }
  }
  func saveSettings(
    _ updated: SettingsFile, speechKey: String, textKey: String, jsonMode: Bool,
    automatic: Bool, finalAutomatic: Bool
  ) async throws {
    guard !locked else { throw VTError.message("请先结束录音和整理再切换服务") }
    if updated.sharedBailian == true, speechKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      let savedKey = await credentialReader(updated.activeSpeech.keyAccount)
      guard !savedKey.isEmpty else { throw AppError("请填写当前地域与业务空间的百炼 API Key") }
    }
    try Task.checkCancellation()
    guard !locked else { throw AppError("请先结束录音和整理再切换服务") }
    let data = try JSONEncoder().encode(updated)
    try await Task.detached(priority: .userInitiated) {
      try updated.saveKeys(speechKey: speechKey, textKey: textKey, write: Vault.save)
    }.value
    let defaults = UserDefaults.standard
    defaults.set(data, forKey: "profiles")
    defaults.set(jsonMode, forKey: "jsonMode")
    defaults.set(automatic, forKey: "liveAnalysis")
    defaults.set(finalAutomatic, forKey: "finalAnalysis")
    settings = updated
    self.jsonMode = jsonMode
    self.automatic = automatic
    self.finalAutomatic = finalAutomatic
    status = "服务配置已保存，密钥保存在钥匙串"
    resumeRepairs()
  }
  func importLegacy(_ folder: URL) {
    guard !locked, flushNotes(), let repository = repository else { return }
    var imported = 0
    do {
      let dirs = try FileManager.default.contentsOfDirectory(
        at: folder, includingPropertiesForKeys: nil)
      for dir in dirs where dir.lastPathComponent != "RecentlyDeleted" {
        let file = dir.appendingPathComponent("meeting.json")
        guard FileManager.default.fileExists(atPath: file.path) else { continue }
        let old = try JSONDecoder().decode(Meeting.self, from: Data(contentsOf: file))
        let importID = vtID(folder.path + old.id)
        if documents.contains(where: { $0.importID == importID }) { continue }
        var next = VTDocument()
        next.title = old.title
        next.created = old.created
        next.importID = importID
        next.notes = old.notes
        next.capture = old.captureState ?? "已导入"
        next.legacyText = [
          "纪要": AnalysisNode.plain(old.summary), "观点": AnalysisNode.plain(old.tree),
          "分歧": AnalysisNode.plain(old.disagreements ?? ""), "待办": AnalysisNode.plain(old.todos),
        ]
        var map: [String: String] = [:]
        for row in old.sentences {
          let sid: String?
          if row.speaker.contains("区分") {
            sid = nil
          } else {
            sid = map[row.speaker] ?? UUID().uuidString
            if map[row.speaker] == nil {
              map[row.speaker] = sid!
              next.speakers.append(VTSpeaker(id: sid!, name: row.speaker))
            }
          }
          next.utterances.append(
            VTUtterance(id: row.id, start: row.start, end: row.end, speakerID: sid, text: row.text))
        }
        let audioFolder = try repository.audioFolder(next.id)
        for rec in old.recordings {
          let from = dir.appendingPathComponent(URL(fileURLWithPath: rec.path).lastPathComponent)
          guard FileManager.default.fileExists(atPath: from.path) else {
            throw VTError.message("有会议录音缺失，导入暂停；原始资料没有改变")
          }
          let to = audioFolder.appendingPathComponent(from.lastPathComponent)
          try FileManager.default.copyItem(at: from, to: to)
          next.audio.append(VTAudio(path: to.path, offset: rec.offset, duration: rec.duration))
        }
        // 连同原始 JSON 保留迁移快照。
        try FileManager.default.copyItem(
          at: file, to: audioFolder.appendingPathComponent("legacy-backup.json"))
        try repository.save(next)
        imported += 1
      }
      refresh()
      if let first = documents.first(where: { !$0.trashed }) { open(first) }
      status = "已导入 \(imported) 场会议；旧目录和原始文件完整保留"
    } catch {
      refresh()
      issue =
        "已导入 \(imported) 场，其余未完成。"
        + ((error as? VTError)?.localizedDescription ?? "请检查所选资料目录、文件权限和磁盘空间")
    }
  }
  func supplementalTranscription(call: ((Recording, String) async throws -> [Sentence])? = nil) {
    guard !locked, !document.trashed, !document.audio.isEmpty, saved,
          repairingID != document.id else { return }
    let cloud = Cloud(config: settings.services)
    manualRepairID = document.id
    busy = true
    generation = Task {
      defer { self.busy = false; self.manualRepairID = nil }
      do {
        let key = await self.credentialReader(cloud.config.speech.keyAccount)
        try Task.checkCancellation()
        guard !key.isEmpty else { throw AppError("未能读取语音密钥，请检查设置和钥匙串权限") }
        var batches: [(audioID: String, span: Range<Double>, rows: [Sentence])] = []
        for (index, audio) in self.document.audio.enumerated() {
          var start = audio.offset
          let end = audio.offset + audio.duration
          while start < end {
            try Task.checkCancellation()
            let stop = min(start + 300, end)
            let clip = try self.checkedClip(audio, meeting: self.document.id, start: start, end: stop)
            self.status = "正在补转写 " + vtTime(start) + " 至 " + vtTime(stop)
            let rows: [Sentence]
            if let call { rows = try await call(clip, key) }
            else {
              rows = try await cloud.diarize(clip, key: key, sliceFrom: audio.offset)
            }
            try Task.checkCancellation()
            let valid = rows.filter {
              !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
              $0.start >= start && $0.end >= $0.start && $0.end <= stop + 0.5
            }
            if valid.isEmpty && self.document.utterances.contains(where: {
              $0.start >= start && $0.start < stop
            }) {
              throw AppError("第\(index + 1)段录音未返回文字，原逐字稿已保留")
            }
            if !valid.isEmpty { batches.append((audio.id, start..<stop, valid)) }
            start = stop
          }
        }
        guard !batches.isEmpty else { throw AppError("补转写未返回文字，原逐字稿和未定稿已保留") }
        let original = self.document
        for batch in batches {
          self.document.mergeSpeech(batch.rows, track: batch.audioID + "|" + String(batch.span.lowerBound))
          self.document.consumeGaps(audioID: batch.audioID, span: batch.span, rows: batch.rows)
        }
        guard self.save(reason: "会后补转写前版本") else {
          self.document = original
          self.status = "补转写未保存，原逐字稿已保留"
          return
        }
        self.filterSpeaker = nil
        self.status = "已补充原文，重叠内容可在未定稿核对"
        self.repairProgressed()
      } catch where Task.isCancelled {
        self.status = "已取消补转写，原逐字稿已保留"
      } catch {
        self.status = "补转写未完成"
        self.issue = (error as? AppError)?.message ?? "补转写失败，旧逐字稿完整保留"
      }
    }
  }
  private func persistStartupTrace(_ trace: VTStartupTrace) {
    let directory = root.appendingPathComponent("diagnostics")
    // 只有阶段、耗时和数字错误码；后台写盘，不作为录音启动的前置步骤。
    diagnosticQueue.async {
      guard let data = try? JSONEncoder().encode(trace) else { return }
      try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try? data.write(
        to: directory.appendingPathComponent("startup-" + trace.id + ".json"), options: .atomic)
    }
  }
  func dismissDraftsNotice() {
    document.draftsNoticeDismissed = true
    save()
  }
  func cancelQuestion() {
    questionToken = UUID()
    questionTask?.cancel()
    questionTask = nil
    asking = false
    if let id = activeQuestionID,
      let index = document.conversation?.firstIndex(where: { $0.id == id && $0.phase == .waiting })
    {
      document.conversation?[index].phase = .cancelled
      save()
    }
    activeQuestionID = nil
  }
  func ask(call: ((VTDocument, String) async throws -> String)? = nil) async {
    let query = question.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !asking, !query.isEmpty, !document.utterances.isEmpty else { return }
    let turn = VTChatTurn(question: query)
    document.conversation = (document.conversation ?? []) + [turn]
    question = ""
    activeQuestionID = turn.id
    let snapshot = document
    let config = settings.services
    let account = settings.meetingAccount
    let loader = credentialReader
    let token = UUID()
    questionToken = token
    asking = true
    guard save() else {
      asking = false
      return
    }
    let task = Task<String, Error> {
      if let call = call {
        return try await retryTransient { try await call(snapshot, query) }
      }
      let key = await loader(account)
      try Task.checkCancellation()
      guard !key.isEmpty else { throw VTError.message("请在设置中保存整理服务的API Key") }
      let text = String(snapshot.transcriptText.prefix(30000))
      let cloud = Cloud(config: config)
      let prompt =
        snapshot.followup(query) + "\n仅基于所给原文回答，不附加片段编号。内容可能被截取，不得声称穷尽会议。"
      return try await retryTransient {
        try await cloud.chat(text: text, question: prompt, key: key)
      }
    }
    questionTask = task
    defer {
      if questionToken == token {
        asking = false
        questionTask = nil
        activeQuestionID = nil
      }
    }
    do {
      let result = VTChatTurn.cleanAnswer(try await task.value)
      guard questionToken == token, document.id == snapshot.id,
        let index = document.conversation?.firstIndex(where: { $0.id == turn.id })
      else { return }
      answer = result
      document.conversation?[index].answer = result
      document.conversation?[index].phase = .answered
      save()
    } catch {
      guard questionToken == token, document.id == snapshot.id,
        let index = document.conversation?.firstIndex(where: { $0.id == turn.id })
      else { return }
      document.conversation?[index].phase = error is CancellationError ? .cancelled : .failed
      document.conversation?[index].answer =
        (error as? VTError)?.localizedDescription
        ?? failureMessage(error, subject: "问答")
      save()
    }
  }
}
