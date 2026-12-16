import Foundation

@main struct WorkspaceChecks {
  @MainActor static func main() async throws {
    let base = URL(fileURLWithPath: CommandLine.arguments[1])
    let response = base.appendingPathComponent("Next/Fixtures/response.json")
    let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(
      "vt-next-workspace-" + UUID().uuidString)
    setenv("VTNEXT_DATA", root.path, 1)
    setenv("VTNEXT_QA", "1", 1)
    let w = VTWorkspace()
    w.loadFixture(response)
    while w.busy { await Task.yield() }
    if w.document.analysis.graph.nodes.count != 9
      || w.document.analysis.states["graph"]?.phase != .ready
    {
      print("诊断：", w.status, w.issue, w.saved, w.document.analysis.states)
      fflush(stdout)
    }
    precondition(
      w.document.analysis.graph.nodes.count == 9
        && w.document.analysis.states["graph"]?.phase == .ready)
    var cachedCalls = 0
    let existing = w.document.analysis.graph
    w.analyze(sections: Set(VTSection.allCases), model: "fictional", scope: "fictional") { _ in
      cachedCalls += 1
      throw VTError.message("同一原文应使用已经校验的缓存")
    }
    while w.busy { await Task.yield() }
    precondition(
      cachedCalls == 0 && w.document.analysis.graph == existing
        && w.document.analysis.states["graph"]?.phase == .ready)
    let id = w.document.id
    let task = w.document.analysis.tasks[0].id
    w.toggleTask(task)
    let next = VTWorkspace()
    precondition(next.document.id == id && next.document.completed.contains(task))
    let before = next.document.analysis
    next.analyze(sections: [.graph], model: "broken", scope: "bad") { _ in "invalid" }
    while next.busy { await Task.yield() }
    precondition(
      next.document.analysis.graph == before.graph
        && next.document.analysis.states["graph"]?.phase == .failed)
    var gate: CheckedContinuation<Void, Never>?
    next.analyze(sections: Set(VTSection.allCases), model: "delayed", scope: "delayed") { _ in
      await withCheckedContinuation { gate = $0 }
      return try String(contentsOf: response, encoding: .utf8)
    }
    while gate == nil { await Task.yield() }
    let lockedID = next.document.id
    next.create()
    precondition(next.document.id == lockedID)
    next.document.utterances.append(
      VTUtterance(id: "u-new", start: 180, end: 190, speakerID: nil, text: "虚构新增发言"))
    next.document.invalidate()
    gate?.resume()
    while next.busy { await Task.yield() }
    precondition(next.document.analysis.states["graph"]?.phase == .stale)
    next.document.protected.insert("graph")
    let protectedGraph = next.document.analysis.graph
    next.analyze(sections: Set(VTSection.allCases), model: "fictional", scope: "protected") { _ in
      try String(contentsOf: response, encoding: .utf8)
    }
    while next.busy { await Task.yield() }
    precondition(next.document.analysis.graph == protectedGraph)
    next.document.protected = []
    next.save()
    let repo = next.repository!
    // 模拟异常进程留下的PCM，恢复不删除原件、不上传。
    let folder = try repo.audioFolder(id)
    let pcm = folder.appendingPathComponent("audio-fictional.pcm")
    try Data(repeating: 0, count: 32000).write(to: pcm)
    try Data("{\"offset\":200}".utf8).write(to: pcm.appendingPathExtension("capture.json"))
    let candidates = try VTRecovery.scan(repository: repo)
    precondition(candidates.count == 1)
    // 上一次恢复只写出文件头时，再次恢复另建完整文件，不覆盖或删除旧残片。
    try Data([1, 2, 3]).write(to: candidates[0].target)
    let recovered = try candidates[0].recover()
    precondition(
      recovered.offset == 200 && recovered.duration == 1
        && FileManager.default.fileExists(atPath: pcm.path))
    next.document.audio.append(recovered)
    next.save()
    let afterRecovery = try VTRecovery.scan(repository: repo)
    precondition(afterRecovery.isEmpty)
    // 旧资料导入复制原件；再导入不会重复创建文档。
    let legacy = root.appendingPathComponent("fictional-legacy")
    var old = Meeting()
    old.title = "虚构旧版会议"
    old.sentences = [Sentence(start: 0, end: 10, text: "虚构发言", speaker: "发言人1")]
    old.notes = "保留旧笔记"
    try MeetingDisk.save(old, root: legacy)
    next.importLegacy(legacy)
    let total = next.documents.count
    next.importLegacy(legacy)
    precondition(next.documents.count == total)
    precondition(
      next.documents.contains { $0.notes == "保留旧笔记" }
        && FileManager.default.fileExists(
          atPath: legacy.appendingPathComponent(old.id).appendingPathComponent("meeting.json").path)
    )
    let restored = next.documents.first { $0.id == id }!
    next.moveToTrash([id])
    precondition(next.documents.first { $0.id == id }!.trashed)
    next.moveToTrash([id], restore: true)
    precondition(!next.documents.first { $0.id == id }!.trashed)
    precondition(restored.analysis.graph.nodes.count == 9)
    next.create()
    next.document.title = "虚构声音身份测试"
    let speechA = Wire.sentence(
      ["text": "虚构发言甲", "begin_time": 0, "end_time": 1000, "speaker_id": 0], offset: 0)!
    let speechB = Wire.sentence(
      ["text": "虚构发言乙", "begin_time": 1000, "end_time": 2000, "speaker_id": 1], offset: 0)!
    next.recorder.onSentence(speechA, true, "segment-test")
    next.recorder.onSentence(speechB, true, "segment-test")
    let identityA = next.document.utterances[0].speakerID!
    precondition(next.document.speaker(identityA) == "发言人1" && next.document.speakers.count == 2)
    next.document.audio.append(VTAudio(path: "fictional-not-read.wav", offset: 0, duration: 2))
    next.recorder.onSentence(speechA, true, "segment-test")
    precondition(
      next.document.utterances.last!.speakerID == identityA && next.document.speakers.count == 2)
    next.recorder.onSentence(Sentence(start: 3, end: 4, text: "尚未区分的声音"), true, "segment-test")
    precondition(
      next.document.utterances.last!.speakerID == nil && next.document.speakers.count == 2)
    next.document.analysis.graph.nodes = [
      VTNode(
        id: "speaker-node", kind: .position, title: "原文观点", detail: "虚构观点", speakerID: identityA,
        sourceIDs: [next.document.utterances[0].id])
    ]
    precondition(next.renameSpeaker(identityA, name: "张经理"))
    precondition(
      next.document.utterances.filter { $0.speakerID == identityA }.count == 2
        && next.document.speaker(next.document.analysis.graph.nodes[0].speakerID) == "张经理")
    let reopenedIdentity = VTWorkspace()
    precondition(reopenedIdentity.document.speakers.first { $0.id == identityA }?.name == "张经理")
    let identityHistory = try reopenedIdentity.repository!.history(reopenedIdentity.document.id)
    precondition(
      identityHistory.contains { $0.1 == "统一修改发言人身份" && $0.2.speaker(identityA) == "发言人1" })
    next.partial = "虚构临时文字"
    next.answer = "虚构上一场回答"
    next.question = "虚构问题"
    next.create()
    precondition(next.partial.isEmpty && next.question.isEmpty && next.answer.isEmpty)
    next.partial = "虚构临时文字"
    next.open(restored)
    precondition(next.partial.isEmpty)
    next.recorder.onDraft(VTDraft(id: "fictional-segment", text: "虚构未定稿"))
    precondition(next.partial.isEmpty && next.document.unfinished?.first?.text == "虚构未定稿")
    let documentID = next.document.id
    next.renameMeeting(documentID, title: "虚构重命名会议")
    let named = try next.repository!.load(documentID)!
    precondition(named.title == "虚构重命名会议" && named.utterances == restored.utterances)
    next.recording = true
    next.document.notes = "改名前刚记下的要点"
    next.renameMeeting(documentID, title: "  录音时改名  ")
    let renamed = try next.repository!.load(documentID)!
    precondition(next.recording && renamed.title == "录音时改名" && renamed.notes == next.document.notes)
    precondition(next.document.title == renamed.title && next.visible.contains { $0.title == renamed.title })
    next.recording = false
    next.renameMeeting(documentID, title: "  ")
    precondition(next.document.title == renamed.title && !next.issue.isEmpty)
    next.issue = ""
    let renameOther = next.documents.first { $0.id != documentID }!.id
    next.renameMeeting(renameOther, title: "虚构列表内编辑")
    precondition(
      next.document.id == documentID
        && next.documents.first { $0.id == renameOther }!.title == "虚构列表内编辑")
    let batch = Set([documentID, renameOther])
    next.moveToTrash(batch)
    precondition(next.documents.filter { batch.contains($0.id) && $0.trashed }.count == 2)
    next.moveToTrash(batch, restore: true)
    precondition(next.documents.filter { batch.contains($0.id) && !$0.trashed }.count == 2)
    next.question = "虚构旧会议问题"
    var replyGate: CheckedContinuation<String, Never>?
    let questionRun = Task {
      await next.ask(call: { _, _ in await withCheckedContinuation { replyGate = $0 } })
    }
    try await eventually { replyGate != nil }
    precondition(next.asking && !next.busy)
    next.create()
    replyGate?.resume(returning: "不应进入新会议的回答")
    await questionRun.value
    precondition(next.answer.isEmpty && !next.asking && next.question.isEmpty)
    print("PASS: 问答不锁住会议切换；切换后取消旧请求，迟到回答不进入新会议。")
    next.open(restored)
    next.question = "虚构第一条问题"
    var chatGate: CheckedContinuation<String, Never>?
    let chatRun = Task {
      await next.ask(call: { _, _ in await withCheckedContinuation { chatGate = $0 } })
    }
    try await eventually { chatGate != nil }
    precondition(next.question.isEmpty && next.document.conversation?.last?.question == "虚构第一条问题")
    next.question = "虚构下一条草稿"
    chatGate?.resume(returning: "**虚构回答一**")
    await chatRun.value
    precondition(next.question == "虚构下一条草稿" && next.document.conversation?.last?.phase == .answered)
    await next.ask(call: { document, _ in
      precondition(document.followup("追问").contains("虚构回答一"))
      return "虚构回答二"
    })
    precondition(next.question.isEmpty && next.document.conversation?.suffix(2).count == 2)
    let kept = next.document.unfinished
    next.dismissDraftsNotice()
    let chatReload = try next.repository!.load(next.document.id)!
    precondition(
      chatReload.conversation?.last?.answer == "虚构回答二" && chatReload.draftsNoticeDismissed == true
        && chatReload.unfinished == kept)
    let firstID = UUID().uuidString
    let secondID = UUID().uuidString
    let expected = "第一项（暂定）定在 12 月 13 日。\n第二项预算为 1,250 元。见 [12:35]。"
    let raw = "第一项（暂定）定在 12 月 13 日（[\(firstID)]、[\(secondID)]）。\n第二项预算为 1,250 元（[\(firstID)]）。见 [12:35]。"
    next.question = "测试会议问答"
    await next.ask(call: { _, _ in raw })
    precondition(next.answer == expected && next.document.conversation?.last?.answer == expected)
    var oldChat = next.document
    oldChat.conversation = [VTChatTurn(question: "原问题", answer: raw, phase: .answered)]
    precondition(oldChat.conversationText.contains(expected) && oldChat.followup("新问题").contains(expected))
    precondition(oldChat.conversation?.first?.answer == raw)
    print("PASS: 清理新旧回答中的片段编号，保留分段、金额、括号及时间，历史存档原文不变。")
    try await checkLocalFirst(root)
    try await checkWorkspaceLocalFirst()
    print("PASS: 提交后立即清空输入，连续问答保留及重开，回答不覆盖下一条草稿；未定稿提示关闭后原文保留。")
    try await checkRecorderRecovery(root)
    try await checkRecorderGapsAndFailure(root)
    try await checkRetryBudget(root)
    try await checkCredentialRetry(root)
    try await checkCredentialWaiting(root)
    checkInterruptedDuration()
    try await checkLateStart(root)
    try await checkAnalysisRetry(response)
    try await checkAskRetry()
    try await checkEmptyTranscription()
    try await checkRepairPreservesCorrections()
    try await checkGapQueue()
    try await checkIndependentFinalization()
    try await checkSplitCoverage()
    try await checkAnalysisCredentials()
    try await checkCredentialDeadlineAndNotes()
    try await checkBailianSettings()
    try await checkSingleKeyRequests(response)
    print("PASS: 新建/切换清理临时稿；未定稿持久化；列表内改名不切换会议；批量删除/恢复。")
    print("PASS: 识别结果边界的两个声音→发言人1/2；结束后尾句身份不漂移；无分离结果不造编号；统一命名同步及重开、历史保留。")
    print(
      "PASS: 工作台真实处理入口→API响应模拟→持久化重开；任务状态；错误保留；处理中切换保护；增量原文失效；人工保护；PCM异常恢复；旧版迁移幂等与原件保留；最近删除恢复。未联网/未调用麦克风或真实密钥。"
    )
  }
}

final class FakeLocalCapture: VTLocalCapture {
  var onEvent: ((String, Int) -> Void)?
  var push: ((Data) -> Void)?
  var meter: ((Float) -> Void)?
  var failRecording: (() -> Void)?
  var failFinalization = false
  var stopped = false
  var seconds: Double = 0
  func start(
    directory: URL, offset: Double, yield: @escaping (Data) -> Void,
    level: @escaping (Float) -> Void, interrupted: @escaping () -> Void, fail: @escaping () -> Void
  ) async throws {
    stopped = false
    failRecording = fail
    push = yield
    meter = level
  }
  func duration() -> Double { seconds }
  func stop() throws -> (URL, Double)? {
    stopped = true
    if failFinalization { throw AppError("模拟磁盘写入失败") }
    return (URL(fileURLWithPath: "/private/tmp/fictional-capture.wav"), seconds)
  }
}
@MainActor final class FakeSpeechSocket: VTSpeechSocket {
  var sent: [URLSessionWebSocketTask.Message] = []
  var queued: [URLSessionWebSocketTask.Message] = []
  var pending: CheckedContinuation<URLSessionWebSocketTask.Message, Error>?
  var closed = false
  func resume() {}
  func send(_ message: URLSessionWebSocketTask.Message) async throws { sent.append(message) }
  func receive() async throws -> URLSessionWebSocketTask.Message {
    if !queued.isEmpty { return queued.removeFirst() }
    return try await withCheckedThrowingContinuation { pending = $0 }
  }
  func close() {
    closed = true
    let p = pending
    pending = nil
    p?.resume(throwing: CancellationError())
  }
  func event(_ name: String, id: String, row: [String: Any]? = nil) throws {
    var event: [String: Any] = ["header": ["event": name, "task_id": id]]
    if let row = row { event["payload"] = ["output": ["sentence": row]] }
    let message = URLSessionWebSocketTask.Message.data(try Wire.json(event))
    if let p = pending {
      pending = nil
      p.resume(returning: message)
    } else {
      queued.append(message)
    }
  }
}
@MainActor func eventually(_ predicate: () -> Bool) async throws {
  for _ in 0..<1500 {
    if predicate() { return }
    try await Task.sleep(nanoseconds: 1_000_000)
  }
  throw VTError.message("虚构事件未在预期时间内完成")
}
@MainActor func checkRecorderRecovery(_ root: URL) async throws {
  let capture = FakeLocalCapture()
  var sockets: [FakeSpeechSocket] = []
  var clock = Date(timeIntervalSince1970: 1000)
  let r = VTRecorder(
    permission: { true }, makeCapture: { capture },
    makeSocket: { _ in
      let s = FakeSpeechSocket()
      sockets.append(s)
      return s
    }, now: { clock })
  var profile = SpeechProfile()
  profile.workspace = "fictional-workspace"
  profile.quietSpeech = true
  var text: [String] = []
  var drafts: [VTDraft] = []
  var audio: [VTAudio] = []
  r.onSentence = { s, _, _ in text.append(s.text) }
  r.onDraft = { drafts.append($0) }
  r.onAudio = { audio.append($0) }
  try await r.start(folder: root, offset: 10, profile: profile, key: "fictional-only")
  try await eventually { sockets.count == 1 && !sockets[0].sent.isEmpty }
  let old = sockets[0]
  let oldID = r.sessionID
  if case .string(let command) = old.sent[0] {
    let obj = try Wire.object(Data(command.utf8))
    let parameters = (obj["payload"] as! [String: Any])["parameters"] as! [String: Any]
    precondition(
      parameters["max_sentence_silence"] as? Int == 800
        && parameters["speech_noise_threshold"] as? Double == -0.1)
  } else {
    preconditionFailure("未发送启动命令")
  }
  try old.event("task-started", id: oldID)
  try await eventually { r.health.phase == .live }
  capture.seconds = 2
  capture.push?(Data([1, 2]))
  try await eventually { old.sent.count == 2 }
  try old.event(
    "result-generated", id: oldID,
    row: ["text": "虚构尚未定稿", "begin_time": 0, "end_time": 1000, "sentence_end": false])
  try await eventually { !text.isEmpty }
  // 长静默后断续开口，每次间隔6秒。过早重连或一直不重连都会失败。
  var levelTicks = 0
  r.onLevel = { _ in levelTicks += 1 }
  clock = clock.addingTimeInterval(180)
  capture.meter?(0.5)
  try await eventually { levelTicks == 1 }
  for index in 2...6 {
    r.checkHealth()
    precondition(r.health.phase == .live)
    clock = clock.addingTimeInterval(6)
    capture.meter?(0.5)
    try await eventually { levelTicks == index }
  }
  r.checkHealth()
  precondition(
    r.health.phase == .retrying && r.state == .recording && !capture.stopped
      && drafts.first?.text == "虚构尚未定稿")
  try await eventually { sockets.count == 2 && !sockets[1].sent.isEmpty }
  let automatic = sockets[1]
  try automatic.event("task-started", id: r.sessionID)
  try await eventually { r.health.phase == .live }
  precondition(!capture.stopped)
  r.reconnect()
  try await eventually { sockets.count == 3 && !sockets[2].sent.isEmpty }
  let fresh = sockets[2]
  let newID = r.sessionID
  precondition(old.closed && oldID != newID)
  try fresh.event("task-started", id: newID)
  try await eventually { r.health.phase == .live }
  try fresh.event(
    "result-generated", id: oldID, row: ["text": "不应接收的旧任务", "begin_time": 0, "sentence_end": true])
  try fresh.event(
    "result-generated", id: newID, row: ["text": "虚构重连后新句", "begin_time": 0, "sentence_end": true])
  try await eventually { text.contains("虚构重连后新句") }
  precondition(!text.contains("不应接收的旧任务"))
  capture.push?(Data([3, 4]))
  try await eventually { fresh.sent.count >= 2 }
  capture.seconds = 4
  try r.stop()
  try fresh.event("task-finished", id: newID)
  try await eventually { r.state == .ended }
  precondition(capture.stopped && audio.count == 1 && audio[0].duration == 4)
  try await r.start(folder: root, offset: 14, profile: profile, key: "")
  try await eventually { r.health.phase == .offline }
  precondition(r.state == .recording && sockets.count == 3)
  try r.stop()
  precondition(r.state == .ended && audio.count == 2)
  print("PASS: 模拟有声无回字→自动重连建立新连接；本地采集不中断；手动重连接续音频；旧任务隔离；结束保存及再次录音。未访问真实麦克风、网络或密钥。")
}

@MainActor func checkRecorderGapsAndFailure(_ root: URL) async throws {
  let capture = FakeLocalCapture()
  var sockets: [FakeSpeechSocket] = []
  let recorder = VTRecorder(
    permission: { true }, makeCapture: { capture },
    makeSocket: { _ in
      let socket = FakeSpeechSocket()
      sockets.append(socket)
      return socket
    })
  var profile = SpeechProfile()
  profile.workspace = "fixture"
  var gaps: [Range<Double>] = []
  var failures: [String] = []
  var statuses: [String] = []
  var files: [VTAudio] = []
  recorder.onGap = { gaps.append($0..<$1) }
  recorder.onCaptureFailure = { failures.append($0) }
  recorder.onStatus = { statuses.append($0) }
  recorder.onAudio = { files.append($0) }
  var gate: CheckedContinuation<String, Never>?
  try await recorder.start(folder: root, offset: 12, profile: profile) {
    await withCheckedContinuation { gate = $0 }
  }
  try await eventually { gate != nil }
  capture.seconds = 17
  for _ in 0..<180 { capture.push?(Data([0, 0])) }
  try await eventually { recorder.trace.events.contains { $0.stage == "startup_buffer_full" } }
  gate?.resume(returning: "fictional-only")
  try await eventually { sockets.count == 1 }
  precondition(gaps == [12..<29])
  try sockets[0].event("task-started", id: recorder.sessionID)
  try await eventually { recorder.health.phase == .live }
  capture.seconds = 21
  try sockets[0].event("result-generated", id: recorder.sessionID,
    row: ["text": "模拟结果", "begin_time": 0, "end_time": 2000, "sentence_end": true])
  try await eventually { recorder.health.lastFinal != nil }
  recorder.connectionFailed("模拟断线", retry: false)
  capture.seconds = 27
  recorder.reconnect()
  try await eventually { sockets.count == 2 }
  precondition(gaps == [12..<29, 31..<39])
  capture.seconds = 30
  recorder.connectionFailed("模拟断线", retry: false)
  try recorder.stop()
  precondition(gaps == [12..<29, 31..<39, 39..<42] && files.count == 1)

  capture.failFinalization = true
  try await recorder.start(folder: root, offset: 42, profile: profile, key: "")
  try await eventually { recorder.health.phase == .offline }
  statuses = []
  capture.failRecording?()
  try await eventually { recorder.state == .paused && !failures.isEmpty }
  precondition(files.count == 1 && !statuses.contains { $0.contains("已保存") })
  precondition(!failures.last!.contains("已保存"))
  print("PASS: 启动溢出和断线后按绝对时间报告缺口，停止时补齐尾段；写盘失败不误报成功。")
}

@MainActor func checkRetryBudget(_ root: URL) async throws {
  let capture = FakeLocalCapture()
  var sockets: [FakeSpeechSocket] = []
  var clock = Date(timeIntervalSince1970: 3000)
  let r = VTRecorder(
    permission: { true }, makeCapture: { capture },
    makeSocket: { _ in
      let s = FakeSpeechSocket()
      sockets.append(s)
      return s
    }, now: { clock })
  var profile = SpeechProfile()
  profile.workspace = "fictional-workspace"
  var status: [String] = []
  r.onStatus = { status.append($0) }
  try await r.start(folder: root, offset: 0, profile: profile, key: "fictional-only")
  try await eventually { sockets.count == 1 && !sockets[0].sent.isEmpty }
  try sockets[0].event("task-started", id: r.sessionID)
  try await eventually { r.health.phase == .live }
  // 连接已稳定工作五分钟，此时预算即便被此前的抖动占满，也应重置后继续重连。
  clock = clock.addingTimeInterval(300)
  r.retryCount = 3
  r.connectionFailed("虚构断线", retry: true)
  precondition(r.health.phase == .retrying && r.retryCount == 1)
  precondition(status.last?.contains("第1次重连") == true)
  r.reconnect()
  r.retryCount = 3
  r.connectionFailed("模拟断网", retry: true)
  precondition(r.health.phase == .offline)
  let previous = sockets.count
  r.networkRestored()
  r.networkRestored()
  try await eventually { sockets.count == previous + 1 }
  r.connectionFailed("模拟鉴权失败", retry: false)
  r.networkRestored()
  precondition(r.health.phase == .offline && sockets.count == previous + 1)
  try r.stop()
  precondition(r.state == .ended)
  print("PASS: 稳定工作过的连接掉线后重置重连预算并继续重连，不整场停在仅本地录音。")
}

@MainActor func checkLocalFirst(_ root: URL) async throws {
  let capture = FakeLocalCapture()
  var secretGate: CheckedContinuation<String, Never>?
  var sockets: [FakeSpeechSocket] = []
  let r = VTRecorder(
    permission: { true }, makeCapture: { capture },
    makeSocket: { _ in
      let s = FakeSpeechSocket()
      sockets.append(s)
      return s
    })
  var profile = SpeechProfile()
  profile.workspace = "fictional-workspace"
  try await r.start(
    folder: root, offset: 0, profile: profile,
    keyProvider: { await withCheckedContinuation { secretGate = $0 } })
  try await eventually { secretGate != nil }
  precondition(r.state == .recording && capture.push != nil && sockets.isEmpty)
  capture.push?(Data([1, 2, 3, 4]))
  try await eventually { r.trace.events.contains { $0.stage == "first_pcm" } }
  // 设备恢复事件不会直接把录音状态变为暂停。
  capture.onEvent?("configuration_stable", 0)
  capture.onEvent?("engine_recovering", 0)
  capture.onEvent?("engine_recovered", 0)
  try await eventually { r.trace.events.contains { $0.stage == "engine_recovered" } }
  precondition(r.state == .recording && !capture.stopped)
  secretGate?.resume(returning: "fictional-only")
  try await eventually { sockets.count == 1 && !sockets[0].sent.isEmpty }
  let id = r.sessionID
  try sockets[0].event("task-started", id: id)
  try await eventually { sockets[0].sent.count >= 2 }
  if case .data(let bytes) = sockets[0].sent[1] {
    precondition(bytes == Data([1, 2, 3, 4]))
  } else {
    preconditionFailure("启动音频缓冲未发送")
  }
  try r.stop(pause: true)
  try sockets[0].event("task-finished", id: id)
  try await eventually { r.state == .paused }
  var delayed: CheckedContinuation<String, Never>?
  try await r.start(
    folder: root, offset: 0, profile: profile,
    keyProvider: { await withCheckedContinuation { delayed = $0 } })
  try await eventually { delayed != nil }
  try r.stop()
  delayed?.resume(returning: "fictional-only")
  try await Task.sleep(nanoseconds: 10_000_000)
  precondition(r.state == .ended && sockets.count == 1)
  let json = String(decoding: try JSONEncoder().encode(r.trace), as: UTF8.self)
  precondition(!json.contains("fictional-only") && !json.contains("fictional-workspace"))
  print("PASS: 凭据未返回时已本地录音；开头音频缓冲接续发送；恢复通知不闪停；暂停继续及结束后迟到凭据不连接；诊断无密钥和配置内容。")
}

@MainActor func checkWorkspaceLocalFirst() async throws {
  let capture = FakeLocalCapture()
  let recorder = VTRecorder(
    permission: { true }, makeCapture: { capture },
    makeSocket: { _ in preconditionFailure("等待凭据时不应连接网络") })
  var keyGate: CheckedContinuation<String, Never>?
  let w = VTWorkspace(
    recorder: recorder, credentialReader: { _ in await withCheckedContinuation { keyGate = $0 } })
  w.finalAutomatic = false
  w.document = VTDocument()
  w.page = "笔记"
  w.renameMeeting(w.document.id, title: "首次打开时命名")
  let firstTitle = try w.repository!.load(w.document.id)?.title
  precondition(firstTitle == "首次打开时命名")
  w.document = VTDocument()
  let id = w.document.id
  w.document.notes = "会前要点"
  precondition(w.save())
  w.document.notes = ""
  precondition(w.save())
  let cleared = try w.repository!.load(id)
  precondition(cleared?.notes == "")
  w.document.notes = "会前要点"
  precondition(w.save())
  await w.start()
  precondition(w.document.id == id && w.document.notes == "会前要点" && w.page == "笔记")
  w.document.notes += "\n会中记录"
  precondition(w.save())
  w.recorder.onSentence(Sentence(start: 0, end: 1, text: "模拟转写"), true, "segment")
  try await eventually { keyGate != nil }
  precondition(w.recording && !w.preparing && capture.push != nil)
  capture.seconds = 2
  capture.push?(Data([0, 0, 0, 0]))
  try await eventually { w.startupTrace.events.contains { $0.stage == "first_pcm" } }
  w.stop()
  keyGate?.resume(returning: "")
  try await eventually { w.recordState == "已结束" }
  let reopened = try w.repository!.load(id)
  precondition(reopened?.notes == "会前要点\n会中记录" && reopened?.utterances.count == 1)
  print("PASS: 会前笔记清空后不恢复旧文字，开启录音不另建会议，转写和停止后笔记仍保留。")
  let path = w.root.appendingPathComponent("diagnostics/startup-" + w.startupTrace.id + ".json")
  try await eventually {
    guard let data = try? Data(contentsOf: path),
      let trace = try? JSONDecoder().decode(VTStartupTrace.self, from: data)
    else { return false }
    return trace.events.contains { $0.stage == "audio_stopped" }
  }
  print("PASS: 工作台实际开始入口先录音后等待凭据，启动指示退出；诊断异步写盘保留完整结束阶段。")
}

@MainActor func checkCredentialRetry(_ root: URL) async throws {
  let capture = FakeLocalCapture()
  let socket = FakeSpeechSocket()
  var reads = 0
  let recorder = VTRecorder(
    permission: { true }, makeCapture: { capture }, makeSocket: { _ in socket })
  var profile = SpeechProfile()
  profile.workspace = "fictional-workspace"
  try await recorder.start(folder: root, offset: 0, profile: profile, keyProvider: {
    reads += 1
    return reads == 1 ? "" : "fictional-only"
  })
  try await eventually { recorder.health.phase == .offline }
  capture.seconds = 12
  recorder.reconnect()
  try await eventually { !socket.sent.isEmpty }
  precondition(reads == 2 && !capture.stopped)
  let id = recorder.sessionID
  var start: Double?
  recorder.onSentence = { sentence, _, _ in start = sentence.start }
  try socket.event("task-started", id: id)
  try socket.event("result-generated", id: id, row: [
    "text": "重连后", "begin_time": 500, "sentence_end": true,
  ])
  try await eventually { start != nil }
  precondition(start == 12.5)
  try recorder.stop()
  try socket.event("task-finished", id: id)
  try await eventually { recorder.state == .ended }
  print("PASS: 读取凭据失败后手动重连重新读取，录音持续，时间轴保持正确。")
}

@MainActor func checkInterruptedDuration() {
  var doc = VTDocument()
  doc.capture = "异常中断，待核对"
  doc.utterances = [
    VTUtterance(id: UUID().uuidString, start: 3, end: 72, speakerID: nil, text: "虚构一"),
    VTUtterance(id: UUID().uuidString, start: 80, end: 238, speakerID: nil, text: "虚构二"),
  ]
  precondition(doc.recordedDuration == 238)
  doc.audio = [VTAudio(path: "a", offset: 0, duration: 152)]
  precondition(doc.recordedDuration == 152)
  doc.audio.append(VTAudio(path: "b", offset: 238, duration: 60))
  precondition(doc.recordedDuration == 298)
  doc.capture = "已导入"
  doc.audio = []
  precondition(doc.recordedDuration == 0)
  print("PASS: 异常中断会话按识别时间轴显示时长；有音频时以最晚结束点为准；续录后时长连续；导入稿不冒充录音。")
}

@MainActor func checkCredentialWaiting(_ root: URL) async throws {
  let capture = FakeLocalCapture()
  let socket = FakeSpeechSocket()
  var reads = 0
  let recorder = VTRecorder(
    permission: { true }, makeCapture: { capture }, makeSocket: { _ in socket })
  var profile = SpeechProfile()
  profile.workspace = "fictional-workspace"
  try await recorder.start(folder: root, offset: 0, profile: profile, keyProvider: {
    reads += 1
    if reads == 1 { try? await Task.sleep(nanoseconds: 60_000_000_000) }
    return reads == 1 ? "" : "fictional-only"
  })
  precondition(recorder.health.phase == .credentials)
  try await Task.sleep(nanoseconds: 6_500_000_000)
  precondition(recorder.health.phase == .credentials)
  precondition(recorder.health.detail.contains("钥匙串"), recorder.health.detail)
  precondition(recorder.trace.events.contains { $0.stage == "credentials_waiting" })
  recorder.reconnect()
  try await eventually { !socket.sent.isEmpty && reads == 2 }
  try recorder.stop()
  try socket.event("task-finished", id: recorder.sessionID)
  try await eventually { recorder.state == .ended }
  print("PASS: 钥匙串读取长时间无响应时给出授权提示，重新连接可再次读取并恢复识别。")
}

@MainActor func checkLateStart(_ root: URL) async throws {
  let capture = FakeLocalCapture()
  let socket = FakeSpeechSocket()
  let recorder = VTRecorder(
    permission: { true }, makeCapture: { capture }, makeSocket: { _ in socket })
  var profile = SpeechProfile()
  profile.workspace = "fictional-workspace"
  try await recorder.start(folder: root, offset: 0, profile: profile, key: "fictional-only")
  try await eventually { !socket.sent.isEmpty }
  let id = recorder.sessionID
  capture.push?(Data([0, 0]))
  try recorder.stop()
  try socket.event("task-started", id: id)
  try await eventually { socket.sent.count == 3 }
  // 即使服务端未返回 task-finished，也应在原定的十秒内解除收尾锁。
  try await Task.sleep(nanoseconds: 10_000_000_000)
  try await eventually { recorder.state == .ended && socket.closed }
  print("PASS: 结束后才返回连接确认，仍发送缓冲和结束命令，服务端无响应时正常解锁。")
}

@MainActor func checkAnalysisRetry(_ response: URL) async throws {
  let w = VTWorkspace()
  w.retryPause = { _ in }
  w.document = VTFixture.source()
  let good = try String(contentsOf: response, encoding: .utf8)
  var calls = 0
  w.analyze(sections: [.minutes, .graph], model: "test", scope: "malformed") { _ in
    calls += 1
    return calls == 1 ? "{broken" : good
  }
  try await eventually { !w.busy }
  precondition(calls == 2 && w.document.analysis.graph.nodes.count == 9
    && w.document.analysis.minutes.count == 3)
  w.document = VTFixture.source()
  calls = 0
  w.analyze(sections: Set(VTSection.allCases), model: "test", scope: "partial") { _ in
    calls += 1
    if calls == 1 { return good.replacingOccurrences(of: "\"tasks\"", with: "\"missing\"") }
    throw URLError(.timedOut)
  }
  try await eventually { !w.busy }
  let result = try w.repository!.load(w.document.id)!.analysis
  precondition(calls == 4 && result.states["tasks"]?.phase == .failed
    && result.states["graph"]?.phase == .ready && result.states["minutes"]?.phase == .ready
    && VTLayout.make(result.graph).items.count == 9 && result.minutes.count == 3)
  let config = VTModelConfig(baseURL: "https://example.invalid", model: "test", jsonMode: true)
  calls = 0
  w.analyze(sections: [.minutes, .graph], model: "test", scope: "empty") { doc in
    try await VTModelClient.request(document: doc, config: config, key: "fake") { _ in
      calls += 1
      return (try VTFixture.envelope("   "), 200)
    }
  }
  try await eventually { !w.busy }
  precondition(calls == 2 && w.document.analysis.graph == result.graph
    && w.document.analysis.minutes == result.minutes && w.document.analysis.states["graph"]?.phase == .failed)
  calls = 0
  w.analyze(sections: [.graph], model: "test", scope: "auth") { doc in
    try await VTModelClient.request(document: doc, config: config, key: "fake") { _ in
      calls += 1
      return (Data(), 401)
    }
  }
  try await eventually { !w.busy }
  precondition(calls == 1 && w.document.analysis.graph == result.graph)
  calls = 0
  w.analyze(sections: [.minutes], model: "test", scope: "truncated") { doc in
    calls += 1
    let id = doc.utterances[0].id
    let minutes = """
      {"minutes":[{"id":"m1","title":"议题","category":"讨论","detail":"测试","sourceIDs":["\(id)"]}]}
      """
    return try await VTModelClient.request(document: doc, config: config, key: "fake") { _ in
      (try VTFixture.envelope(minutes, finish: doc.utterances.count > 3 ? "length" : "stop"), 200)
    }
  }
  try await eventually { !w.busy }
  precondition(calls == 3 && w.document.analysis.minutes.flatMap { $0.sourceIDs } == ["u1", "u4"])
  w.document = VTFixture.source()
  w.document.utterances = [w.document.utterances[0]]
  let paragraph = String(repeating: "前", count: 1500) + String(repeating: "后", count: 1500) + "末"
  w.document.utterances[0].text = paragraph
  w.analyze(sections: [.minutes], model: "test", scope: "split-single-row") { doc in
    let source = doc.utterances[0]
    let minute = """
      {"minutes":[{"id":"item","title":"同一议题","category":"讨论","detail":"\(source.text)","sourceIDs":["\(source.id)"]}]}
      """
    return try await VTModelClient.request(document: doc, config: config, key: "fake") { _ in
      (try VTFixture.envelope(minute, finish: source.text.count > 1500 ? "length" : "stop"), 200)
    }
  }
  try await eventually { !w.busy }
  let parts = w.document.analysis.minutes
  precondition(parts.map(\.detail).joined() == paragraph && parts.allSatisfy { $0.sourceIDs == ["u1"] })
  precondition(w.document.utterances.count == 1 && w.document.utterances.first?.text == paragraph)
  print("PASS: 单行超过 3000 字且返回截断时，自动拆分并合并同名纪要，保留原文及出处。")
  // 网络瞬时中断自动退避重试，恢复后照常产出纪要。
  w.document = VTFixture.source()
  calls = 0
  w.analyze(sections: [.minutes, .graph], model: "test", scope: "transient-network") { _ in
    calls += 1
    if calls == 1 { throw URLError(.networkConnectionLost) }
    return good
  }
  try await eventually { !w.busy }
  precondition(calls == 2 && w.document.analysis.minutes.count == 3
    && w.document.analysis.graph.nodes.count == 9
    && w.document.analysis.states["minutes"]?.phase == .ready)
  // 限流（429）同样重试，第三次成功。
  calls = 0
  w.analyze(sections: [.minutes], model: "test", scope: "transient-limited") { doc in
    try await VTModelClient.request(document: doc, config: config, key: "fake") { _ in
      calls += 1
      return calls < 3 ? (Data(), 429) : (try VTFixture.envelope(good), 200)
    }
  }
  try await eventually { !w.busy }
  precondition(calls == 3 && w.document.analysis.minutes.count == 3
    && w.document.analysis.states["minutes"]?.phase == .ready)
  print("PASS: 空内容和无效 JSON 只重试一次，鉴权失败不重试，网络中断与限流自动退避重试，截断拆分合并；待办重试超时不丢失纪要和可视化观点图，重开后可用。")
}

@MainActor func checkAskRetry() async throws {
  let w = VTWorkspace()
  w.retryPause = { _ in }
  w.document = VTFixture.source()
  var calls = 0
  w.question = "测试问答重试"
  await w.ask { _, _ in
    calls += 1
    if calls == 1 { throw URLError(.timedOut) }
    return "仅基于原文的回答"
  }
  precondition(
    calls == 2 && w.answer == "仅基于原文的回答"
      && w.document.conversation?.last?.phase == .answered
      && w.document.conversation?.last?.answer == "仅基于原文的回答")
  calls = 0
  w.question = "超时耗尽"
  await w.ask { _, _ in
    calls += 1
    throw URLError(.timedOut)
  }
  precondition(
    calls == 3 && w.document.conversation?.last?.phase == .failed
      && (w.document.conversation?.last?.answer.contains("问答请求超时") ?? false))
  print("PASS: 问答遇到超时自动退避重试，耗尽后保留可读的失败原因。")
}

@MainActor func checkEmptyTranscription() async throws {
  let w = VTWorkspace(credentialReader: { _ in "fake" })
  w.document = VTFixture.source()
  let folder = try w.repository!.audioFolder(w.document.id)
  for (name, length) in [("first.wav", 60), ("second.wav", 100)] {
    try writeSyntheticWav(folder.appendingPathComponent(name), seconds: length)
  }
  w.document.audio = [
    VTAudio(path: folder.appendingPathComponent("first.wav").path, offset: 0, duration: 60),
    VTAudio(path: folder.appendingPathComponent("second.wav").path, offset: 60, duration: 100),
  ]
  w.document.unfinished = [VTDraft(id: "draft", text: "待核对")]
  let original = w.document
  precondition(w.save())
  w.supplementalTranscription { audio, _ in
    [Sentence(start: audio.offset, end: audio.offset + 1, text: audio.offset == 0 ? "虚构结果" : "  ")]
  }
  try await eventually { !w.busy }
  let stored = try w.repository!.load(original.id)
  precondition(!w.busy && !w.issue.isEmpty && w.document == original && stored == original)
  var gate: CheckedContinuation<[Sentence], Never>?
  w.supplementalTranscription { _, _ in
    await withCheckedContinuation { gate = $0 }
  }
  try await eventually { gate != nil }
  w.cancel()
  gate?.resume(returning: [Sentence(start: 0, end: 1, text: "迟到结果")])
  try await eventually { !w.busy }
  precondition(w.document == original && w.status.contains("已取消"))
  print("PASS: 补转写返回空白或取消后收到迟到结果，原逐字稿和未定稿不会被覆盖。")
}

@MainActor func checkAnalysisCredentials() async throws {
  var gate: CheckedContinuation<String, Never>?
  let w = VTWorkspace(credentialReader: { _ in await withCheckedContinuation { gate = $0 } })
  w.document = VTFixture.source()
  w.recording = true
  w.generate()
  try await eventually { gate != nil }
  w.recorder.onSentence(Sentence(start: 180, end: 181, text: "等待期间的新句"), true, "session")
  gate?.resume(returning: "")
  try await eventually { !w.busy }
  precondition(!w.showSettings && w.issue.isEmpty && w.document.utterances.last?.text == "等待期间的新句")
  print("PASS: 等待整理凭据期间仍可接收原文，凭据缺失不弹窗打断录音。")
}

@MainActor func checkBailianSettings() async throws {
  let fresh = SettingsFile.fresh()
  precondition(fresh.sharedBailian == true)
  var speech = fresh.activeSpeech
  speech.workspace = "  ws-fictional  "
  var custom = fresh.activeText
  custom.provider = "compatible"
  custom.baseURL = "https://example.invalid/v1"
  let separate = try fresh.configured(speech: speech, text: custom, shared: false)
  let shared = try separate.configured(speech: speech, text: custom, shared: true)
  precondition(shared.meetingAccount == shared.activeSpeech.keyAccount)
  precondition(shared.meetingText.model == "qwen-plus" && shared.activeText == custom)
  precondition(shared.meetingText.chatURL ==
    "https://ws-fictional.cn-beijing.maas.aliyuncs.com/compatible-mode/v1/chat/completions")
  let saved = try JSONEncoder().encode(shared)
  let reopened = try JSONDecoder().decode(SettingsFile.self, from: saved)
  precondition(reopened == shared && reopened.meetingAccount == shared.meetingAccount)
  var old = try Wire.object(saved)
  old.removeValue(forKey: "sharedBailian")
  let restored = try JSONDecoder().decode(SettingsFile.self, from: Wire.json(old))
  precondition(restored.meetingAccount == custom.keyAccount && restored.meetingText == custom)
  speech.region = "ap-southeast-1"
  let singapore = try shared.configured(speech: speech, text: custom, shared: true)
  precondition(singapore.meetingText.baseURL == "https://ws-fictional.ap-southeast-1.maas.aliyuncs.com/compatible-mode/v1"
    && singapore.meetingAccount != shared.meetingAccount)
  speech.workspace = "outside.invalid/path"
  do {
    _ = try shared.configured(speech: speech, text: custom, shared: true)
    preconditionFailure("不能将百炼密钥发往自定义地址")
  } catch is AppError {}
  let independent = try reopened.configured(speech: reopened.activeSpeech, text: custom, shared: false)
  precondition(independent == separate && independent.meetingAccount != shared.meetingAccount)

  var writes: [String: String] = [:]
  try shared.saveKeys(speechKey: "  fake-one  ", textKey: "ignored") { writes[$0] = $1 }
  precondition(writes == [shared.meetingAccount: "fake-one"])
  try separate.saveKeys(speechKey: "", textKey: "fake-two") { writes[$0] = $1 }
  precondition(writes[custom.keyAccount] == "fake-two" && writes.count == 2)
  precondition(!String(decoding: saved, as: UTF8.self).contains("fake-one"))
  print("PASS: 一个百炼密钥，地域与空间隔离，旧配置兼容，独立接口切换和钥匙串写入范围。")
}

private final class MeetingTransport: URLProtocol {
  static var response = ""
  static var requests: [URLRequest] = []
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    Self.requests.append(request)
    let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: try! VTFixture.envelope(Self.response))
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}

@MainActor func checkSingleKeyRequests(_ response: URL) async throws {
  let previous = Network.shared.session
  let config = URLSessionConfiguration.ephemeral
  config.protocolClasses = [MeetingTransport.self]
  Network.shared.session = URLSession(configuration: config)
  defer { Network.shared.session = previous }
  MeetingTransport.response = try String(contentsOf: response, encoding: .utf8)
  var reads: [String] = []
  let w = VTWorkspace(credentialReader: { account in
    reads.append(account)
    return "fictional-stored"
  })
  var speech = w.settings.activeSpeech
  speech.workspace = "ws-test"
  var text = w.settings.activeText
  text.provider = "compatible"
  text.baseURL = "https://other.invalid/v1"
  let draft = try w.settings.configured(speech: speech, text: text, shared: true)
  let original = w.document
  var report: [VTServiceCheck: String] = [:]
  await w.checkServices(draft, speechKey: "fake-one", textKey: "ignored", jsonMode: false,
    handshake: { cloud, key in
      precondition(cloud.config.host == speech.host && key == "fake-one")
      return "握手通过"
    }, report: { report[$0] = $1 })
  precondition(report.count == 4 && report.values.allSatisfy { $0.isEmpty })
  precondition(w.document == original && reads.isEmpty && MeetingTransport.requests.count == 2)
  precondition(MeetingTransport.requests.allSatisfy {
    $0.url?.absoluteString == draft.meetingText.chatURL
      && $0.value(forHTTPHeaderField: "Authorization") == "Bearer fake-one"
  })

  w.settings = draft
  w.document = VTFixture.source()
  w.generate()
  try await eventually { !w.busy }
  precondition(w.document.analysis.minutes.count == 3 && w.document.analysis.graph.nodes.count == 9)
  MeetingTransport.response = "虚构答案"
  w.question = "虚构问题"
  await w.ask()
  precondition(w.answer == "虚构答案" && reads == [speech.keyAccount, speech.keyAccount])
  precondition(MeetingTransport.requests.count == 4 && MeetingTransport.requests.suffix(2).allSatisfy {
    $0.url?.absoluteString == draft.meetingText.chatURL
      && $0.value(forHTTPHeaderField: "Authorization") == "Bearer fictional-stored"
  })

  let separate = try draft.configured(speech: speech, text: text, shared: false)
  await w.checkServices(separate, speechKey: "fake-one", textKey: "fake-two", jsonMode: true,
    handshake: { _, _ in throw AppError("模拟识别故障") }, report: { report[$0] = $1 })
  precondition(report[.speech] == "模拟识别故障" && report[.minutes] != ""
    && report[.graph] != "" && report[.chat] == "")
  precondition(MeetingTransport.requests.count == 6 && MeetingTransport.requests.suffix(2).allSatisfy {
    $0.url?.absoluteString == text.chatURL
      && $0.value(forHTTPHeaderField: "Authorization") == "Bearer fake-two"
  })
  print("PASS: 测试不保存或切换会议，识别、纪要、观点图、问答分别报告；整理和追问使用同一百炼密钥，独立地址仅收到独立密钥。")
}

func writeSyntheticWav(_ file: URL, seconds: Int) throws {
  let bytes = seconds * 32000
  try (Wire.wavHeader(bytes: UInt32(bytes)) + Data(repeating: 1, count: bytes)).write(to: file)
}

@MainActor func checkRepairPreservesCorrections() async throws {
  let w = VTWorkspace(credentialReader: { _ in "fixture" })
  w.create()
  let old = VTUtterance(id: "retained", start: 0, end: 3, speakerID: "s1", text: "人工修订")
  w.document.speakers = [VTSpeaker(id: "s1", name: "测试人员")]
  w.document.utterances = [old]
  let file = try w.repository!.audioFolder(w.document.id).appendingPathComponent("synthetic.wav")
  try writeSyntheticWav(file, seconds: 10)
  w.document.audio = [VTAudio(path: file.path, offset: 0, duration: 10)]
  w.document.queueGaps([5..<7, 8..<9], audio: w.document.audio[0], service: w.gapService)
  precondition(w.save())
  w.supplementalTranscription { _, _ in
    [Sentence(start: 0, end: 3, text: "错误的替代文字"), Sentence(start: 5, end: 7, text: "缺失的发言")]
  }
  try await eventually { !w.busy }
  guard w.document.utterances.first == old, w.document.utterances.count == 2,
    w.document.speaker("s1") == "测试人员" else { throw AppError("补转写覆盖了人工校订或身份") }
  let reloaded = try w.repository!.load(w.document.id)
  guard reloaded?.pendingGaps?.map(\.start) == [8] else { throw AppError("手动补转写没有准确清除已覆盖的任务") }
  w.finalAutomatic = false
  w.recordState = "已暂停"
  w.document.capture = w.recordState
  w.stop()
  guard w.recordState == "已结束" else { throw AppError("暂停后不能直接结束") }
  print("PASS: 补转写保留修订、来源编号和姓名，补入遗漏发言，暂停后直接结束")
}

@MainActor func checkCredentialDeadlineAndNotes() async throws {
  let memory = MemoryCredentials()
  let started = DispatchSemaphore(value: 0)
  let release = DispatchSemaphore(value: 0)
  let finished = DispatchSemaphore(value: 0)
  let secondRead = DispatchSemaphore(value: 0)
  DispatchQueue.global().async {
    let value = memory.value(for: "waiting") {
      started.signal()
      release.wait()
      return "fictional"
    }
    precondition(value == nil)
    finished.signal()
  }
  precondition(started.wait(timeout: .now() + 2) == .success)
  DispatchQueue.global().async {
    precondition(memory.value(for: "other") { "fixture" } == "fixture")
    memory.clear()
    secondRead.signal()
  }
  precondition(secondRead.wait(timeout: .now() + 2) == .success)
  release.signal()
  precondition(finished.wait(timeout: .now() + 2) == .success)
  precondition(!memory.contains("waiting"))

  var timeoutGate: CheckedContinuation<String, Never>?
  let stalled = VTWorkspace(
    credentialReader: { _ in await withCheckedContinuation { timeoutGate = $0 } },
    credentialTimeout: 80_000_000)
  stalled.document = VTFixture.source()
  stalled.generate()
  try await eventually { timeoutGate != nil && !stalled.locked }
  precondition(stalled.showSettings)
  timeoutGate?.resume(returning: "")

  var cancelGate: CheckedContinuation<String, Never>?
  let w = VTWorkspace(credentialReader: { _ in await withCheckedContinuation { cancelGate = $0 } })
  w.document = VTFixture.source()
  w.generate()
  try await eventually { cancelGate != nil }
  w.cancel()
  try await eventually { !w.locked }
  precondition(!w.showSettings)
  w.create()
  let first = w.document
  cancelGate?.resume(returning: "")
  for i in 1...100 { w.editNotes("虚构笔记第\(i)行", for: first.id) }
  let repo = w.repository!
  let before = try repo.load(first.id)
  precondition(w.document.notes == "虚构笔记第100行" && before?.notes.isEmpty == true)
  w.open(first)
  let after = try repo.load(first.id)
  precondition(after?.notes == "虚构笔记第100行" && w.document.notes == after?.notes)
  w.editNotes("切换前最后一笔", for: first.id)
  w.create()
  let switched = try repo.load(first.id)
  precondition(switched?.notes == "切换前最后一笔")
  let second = w.document.id
  w.editNotes("已退出的旧编辑器", for: first.id)
  precondition(w.document.notes.isEmpty)
  w.editNotes("等待自动保存", for: second)
  try await eventually { !w.notesPending }
  let saved = try repo.load(second)
  precondition(saved?.notes == "等待自动保存")
  w.editNotes("移入最近删除前的最后一笔", for: second)
  w.moveToTrash([second])
  let trash = try repo.load(second)
  precondition(trash?.trashed == true && trash?.notes == "移入最近删除前的最后一笔")
  print("PASS: 凭据读取超时与取消及时解锁；笔记立即可用，合并落盘、自动保存、切换与移入最近删除均保留。")
}

@MainActor func checkGapQueue() async throws {
  let w = VTWorkspace(credentialReader: { _ in "fixture" })
  w.create()
  let id = w.document.id
  let file = try w.repository!.audioFolder(id).appendingPathComponent("sample.wav")
  var wav = Wire.wavHeader(bytes: 96000)
  for v in [UInt8(1), 2, 3] { wav.append(Data(repeating: v, count: 32000)) }
  try wav.write(to: file)
  let audio = VTAudio(path: file.path, offset: 10, duration: 3)
  do {
    _ = try w.checkedClip(audio, meeting: UUID().uuidString, start: 10, end: 11)
    preconditionFailure("错指其他会议的录音必须拒绝")
  } catch is AppError {}
  let invalid = file.deletingLastPathComponent().appendingPathComponent("invalid.wav")
  try Data(repeating: 0, count: 32044).write(to: invalid)
  do {
    _ = try Cloud.wavSlice(Recording(path: invalid.path, offset: 0, duration: 1), from: 0)
    preconditionFailure("不是有效录音")
  } catch is AppError {}
  w.recorder.onState(.starting)
  w.recorder.onState(.recording)
  w.recorder.onGap(11, 11.5)
  w.recorder.onState(.finishing)
  w.recorder.onAudio(audio)
  let staged = try w.repository!.load(id)!
  guard staged.pendingGaps?.contains(where: { $0.start <= 11 && $0.end >= 11.5 }) == true else {
    throw AppError("收尾窗口内缺少已知断线片段")
  }
  w.recorder.onGap(11.2, 12)
  w.recorder.onState(.ended)
  let queued = try w.repository!.load(id)!
  precondition(queued.pendingGaps?.count == 1)
  let next = VTWorkspace(credentialReader: { _ in "fixture" })
  next.settings = w.settings
  next.open(queued)
  var calls = 0
  next.gapRequest = { clip, offset in
    calls += 1
    precondition(clip.offset == 11 && clip.duration == 1)
    let bytes = try Cloud.wavSlice(clip, from: offset)
    precondition(bytes == Wire.wavHeader(bytes: 32000) + Data(repeating: 2, count: 32000))
    throw AppError("模拟离线")
  }
  next.resumeRepairs()
  await next.repairWorker?.value
  precondition(calls == 1 && next.document.pendingGaps?.count == 1)
  next.refresh()
  let waiting = try next.repository!.load(id)!
  precondition(waiting.pendingGaps?.first?.retry == .manual)
  next.networkChanged(false)
  next.networkChanged(true)
  await next.repairWorker?.value
  next.resumeRepairs()
  await next.repairWorker?.value
  guard calls == 1 else { throw AppError("无关事件导致重复上传") }
  next.moveToTrash([id])
  next.resumeRepairs()
  await next.repairWorker?.value
  precondition(calls == 1)
  next.moveToTrash([id], restore: true)
  next.gapRequest = { _, _ in
    calls += 1
    next.create()
    return [Sentence(start: 11, end: 12, text: "缺口发言")]
  }
  next.open(try next.repository!.load(id)!)
  next.resumeRepairs(retryCurrent: true)
  await next.repairWorker?.value
  let fixed = try next.repository!.load(id)!
  precondition(next.document.id != id && next.document.utterances.isEmpty)
  precondition(fixed.pendingGaps == nil && fixed.utterances.map(\.text) == ["缺口发言"])
  next.resumeRepairs()
  await next.repairWorker?.value
  precondition(calls == 2)
  var longDoc = VTDocument()
  longDoc.queueGaps([0..<610], audio: VTAudio(path: "", offset: 0, duration: 610), service: "sample")
  precondition(longDoc.pendingGaps?.map { $0.end - $0.start } == [300, 300, 10])
  print("PASS: 断线任务持久化、精确音频切片、离线重试、回收站隔离、跨会回写及幂等")
}

@MainActor func checkIndependentFinalization() async throws {
  var reads = 0
  let w = VTWorkspace(credentialReader: { _ in
    reads += 1
    return reads == 2 ? "fixture" : ""
  })
  w.create()
  w.document.utterances = [VTUtterance(id: "one", start: 0, end: 1, text: "虚构测试")]
  let file = try w.repository!.audioFolder(w.document.id).appendingPathComponent("repair.wav")
  try writeSyntheticWav(file, seconds: 3)
  w.document.audio = [VTAudio(path: file.path, offset: 0, duration: 3)]
  w.document.queueGaps([2..<3], audio: w.document.audio[0], service: w.gapService)
  w.recordState = "已暂停"
  w.document.capture = w.recordState
  w.finalAutomatic = true
  w.repairingID = "other"
  w.repairWorker = Task { try? await Task.sleep(nanoseconds: 15_000_000_000) }
  defer { w.repairWorker?.cancel() }
  w.stop()
  try await eventually { reads == 1 && !w.busy }
  precondition(w.recordState == "已结束" && w.repairingID == "other")
  w.repairWorker?.cancel()
  w.repairWorker = nil
  w.repairingID = nil
  w.gapRequest = { _, _ in [Sentence(start: 2, end: 3, text: "补回的测试发言")] }
  w.resumeRepairs()
  await w.repairWorker?.value
  try await eventually { reads == 3 && !w.busy }
  precondition(w.document.utterances.count == 2 && w.document.pendingGaps == nil)
  print("PASS: 其他会议仍在补转写，本场独立整理，补齐后再次整理。")
}

@MainActor func checkSplitCoverage() async throws {
  let w = VTWorkspace(credentialReader: { _ in "fixture" })
  w.create()
  let file = try w.repository!.audioFolder(w.document.id).appendingPathComponent("boundary.wav")
  try writeSyntheticWav(file, seconds: 310)
  w.document.audio = [VTAudio(path: file.path, offset: 0, duration: 310)]
  w.document.queueGaps([295..<305], audio: w.document.audio[0], service: w.gapService)
  precondition(w.save())
  w.supplementalTranscription { clip, _ in
    clip.offset == 0 ? [Sentence(start: 295, end: 299, text: "第一段返回文字")] : []
  }
  try await eventually { !w.busy }
  let gaps = try w.repository!.load(w.document.id)?.pendingGaps
  guard gaps?.count == 1, gaps?.first?.start == 300, gaps?.first?.end == 305 else {
    throw AppError("五分钟边界之后未返回文字的部分丢失")
  }
  print("PASS: 跨五分钟的缺段只核销已返回内容的切片。")
}
