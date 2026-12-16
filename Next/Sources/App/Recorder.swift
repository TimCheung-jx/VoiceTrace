import AVFoundation
import Foundation

protocol VTLocalCapture: AnyObject {
  var onEvent: ((String, Int) -> Void)? { get set }
  func start(
    directory: URL, offset: Double, yield: @escaping (Data) -> Void,
    level: @escaping (Float) -> Void, interrupted: @escaping () -> Void, fail: @escaping () -> Void)
    async throws
  func duration() -> Double
  func stop() throws -> (URL, Double)?
}
// base仅在worker队列读写，事件回调由锁保护。
final class VTSystemCapture: VTLocalCapture, @unchecked Sendable {
  private let worker = DispatchQueue(label: "org.voicetrace.capture.start", qos: .userInitiated)
  private var base: AudioCapture?
  private let eventLock = NSLock()
  private var eventHandler: ((String, Int) -> Void)?
  var onEvent: ((String, Int) -> Void)? {
    get {
      eventLock.lock()
      defer { eventLock.unlock() }
      return eventHandler
    }
    set {
      eventLock.lock()
      eventHandler = newValue
      eventLock.unlock()
    }
  }
  func start(
    directory: URL, offset: Double, yield: @escaping (Data) -> Void,
    level: @escaping (Float) -> Void, interrupted: @escaping () -> Void, fail: @escaping () -> Void
  ) async throws {
    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
      worker.async {
        do {
          let capture = AudioCapture()
          capture.onEvent = self.onEvent
          try capture.start(
            directory: directory, offset: offset, yield: yield, level: level,
            interrupted: interrupted, fail: fail)
          self.base = capture
          done.resume()
        } catch { done.resume(throwing: error) }
      }
    }
  }
  func duration() -> Double { worker.sync { base?.duration() ?? 0 } }
  func stop() throws -> (URL, Double)? { try worker.sync { try base?.stop() } }
}

@MainActor protocol VTSpeechSocket: AnyObject {
  func resume()
  func send(_ message: URLSessionWebSocketTask.Message) async throws
  func receive() async throws -> URLSessionWebSocketTask.Message
  func ping(_ done: @escaping @Sendable (Bool) -> Void)
  func close()
}
extension VTSpeechSocket {
  // 测试连接默认不发送网络心跳；真实连接会覆盖此实现。
  @MainActor func ping(_ done: @escaping @Sendable (Bool) -> Void) { done(true) }
}
@MainActor final class VTURLSpeechSocket: VTSpeechSocket {
  let task: URLSessionWebSocketTask
  init(_ request: URLRequest) { task = Network.shared.session.webSocketTask(with: request) }
  func resume() { task.resume() }
  func send(_ message: URLSessionWebSocketTask.Message) async throws {
    try await task.send(message)
  }
  func receive() async throws -> URLSessionWebSocketTask.Message { try await task.receive() }
  func ping(_ done: @escaping @Sendable (Bool) -> Void) {
    let socket = task
    socket.sendPing { error in done(error == nil) }
  }
  func close() { task.cancel(with: .normalClosure, reason: nil) }
}

@MainActor final class VTRecorder {
  enum State: String {
    case idle = "未开始"
    case starting = "正在启动麦克风"
    case recording = "录音中"
    case paused = "已暂停"
    case finishing = "正在收尾"
    case ended = "已结束"
  }
  private(set) var state: State = .idle
  private(set) var health = VTRecognitionHealth()
  private var audio: VTLocalCapture?
  private var keyProvider: (() async -> String)?
  private var credentialsTask: Task<Void, Never>?
  private var credentialsWatchdog: Task<Void, Never>?
  private var bufferedStart: (AsyncStream<Data>, String, Double)?
  private(set) var trace = VTStartupTrace()
  var onTrace: (VTStartupTrace) -> Void = { _ in }
  private func record(_ stage: String, code: Int = 0) {
    if trace.record(stage, code: code) { onTrace(trace) }
  }
  private var ws: VTSpeechSocket?
  private var receiveTask: Task<Void, Never>?
  private var sendTask: Task<Void, Never>?
  private var watchdog: Task<Void, Never>?
  private var pingTask: Task<Void, Never>?
  private var retryTask: Task<Void, Never>?
  private let relay = VTPCMRelay()
  private(set) var sessionID = ""
  private var captureID = ""
  private var afterStop: State?
  private var offset: Double = 0
  private var coveredThrough: Double = 0
  private var stoppedAt: Double?
  private var ids = Set<String>()
  private var profile = SpeechProfile()
  private var key = ""
  private var latestPartial = ""
  var retryCount = 0
  private var waitingForNetwork = false
  // 自适应本底噪声：安静房间用更低阈值，嘈杂环境不因底噪误判为持续说话。
  private var noiseFloor: Float = -1
  private let permission: () async -> Bool
  private let makeCapture: () -> VTLocalCapture
  private let makeSocket: @MainActor (URLRequest) -> VTSpeechSocket
  private let now: () -> Date
  var onState: (State) -> Void = { _ in }
  var onStatus: (String) -> Void = { _ in }
  var onHealth: (VTRecognitionHealth) -> Void = { _ in }
  var onLevel: (Float) -> Void = { _ in }
  var onSentence: (Sentence, Bool, String) -> Void = { _, _, _ in }
  var onDraft: (VTDraft) -> Void = { _ in }
  var onAudio: (VTAudio) -> Void = { _ in }
  var onGap: (Double, Double) -> Void = { _, _ in }
  var onCaptureFailure: (String) -> Void = { _ in }
  var duration: Double { audio?.duration() ?? 0 }
  init(
    permission: @escaping () async -> Bool = { await AVCaptureDevice.requestAccess(for: .audio) },
    makeCapture: @escaping () -> VTLocalCapture = { VTSystemCapture() },
    makeSocket: (@MainActor (URLRequest) -> VTSpeechSocket)? = nil,
    now: @escaping () -> Date = Date.init
  ) {
    self.permission = permission
    self.makeCapture = makeCapture
    self.makeSocket = makeSocket ?? { VTURLSpeechSocket($0) }
    self.now = now
  }
  func start(folder: URL, offset: Double, profile: SpeechProfile, key: String) async throws {
    try await start(folder: folder, offset: offset, profile: profile, keyProvider: { key })
  }
  func start(
    folder: URL, offset: Double, profile: SpeechProfile, keyProvider: @escaping () async -> String
  ) async throws {
    guard state != .recording && state != .finishing && state != .starting else { return }
    trace = VTStartupTrace()
    record("requested")
    state = .starting
    onState(state)
    onStatus("正在检查麦克风权限…")
    guard await permission() else {
      record("permission_denied")
      state = .idle
      onState(state)
      throw VTError.message("请在系统设置中允许声迹VoiceTrace使用麦克风")
    }
    record("permission_ready")
    self.offset = offset
    waitingForNetwork = false
    coveredThrough = offset
    stoppedAt = nil
    self.profile = profile
    self.key = ""
    retryCount = 0
    health = VTRecognitionHealth()
    onHealth(health)
    noiseFloor = -1
    captureID = UUID().uuidString
    latestPartial = ""
    let expectedCapture = captureID
    sessionID = UUID().uuidString
    var continuation: AsyncStream<Data>.Continuation!
    let startup = AsyncStream<Data>(bufferingPolicy: .bufferingOldest(160)) { continuation = $0 }
    bufferedStart = (startup, sessionID, offset)
    relay.install(continuation, token: sessionID)
    let firstPCM = VTOnce()
    let capture = makeCapture()
    audio = capture
    capture.onEvent = { stage, code in
      Task { @MainActor in
        guard self.captureID == expectedCapture else { return }
        self.record(stage, code: code)
        if stage == "engine_recovering" { self.onStatus("麦克风配置变化，正在自动恢复…") }
        if stage == "engine_recovered" { self.onStatus("麦克风已恢复，继续录音") }
      }
    }
    record("audio_starting")
    onStatus("正在启动麦克风…")
    do {
      try await capture.start(
        directory: folder, offset: offset,
        yield: { [relay] bytes in
          guard !bytes.isEmpty else { return }
          let dropped = relay.push(bytes)
          let first = firstPCM.claim()
          guard first || dropped != nil else { return }
          Task { @MainActor in
            guard self.captureID == expectedCapture else { return }
            if first { self.record("first_pcm") }
            if let token = dropped, self.sessionID == token {
              if self.key.isEmpty {
                self.bufferedStart = nil
                self.relay.finish()
                self.record("startup_buffer_full")
                self.onStatus("本地录音继续，识别正在等待凭据；开头片段待补转写")
              } else {
                self.connectionFailed("识别发送积压", retry: true)
              }
            }
          }
        },
        level: { value in
          Task { @MainActor in
            guard self.captureID == expectedCapture, self.state == .recording else { return }
            self.onLevel(value)
            // 低于界面“检测到声音”的固定阈值时，轻声说话会被误认为静默；
            // 用缓慢跟随的本底噪声判断，既不漏掉轻声，也不把持续底噪当成说话。
            if self.noiseFloor < 0 { self.noiseFloor = min(value, 0.02) }
            let threshold = max(0.02, min(0.04, self.noiseFloor * 2))
            if value > threshold {
              let current = self.now()
              // 短句间的停顿不能反复重置无回字计时。
              let continuous =
                self.health.lastVoice.map { current.timeIntervalSince($0) < 30 } ?? false
              if !continuous { self.health.voiceSince = current }
              self.health.lastVoice = current
            } else if value < self.noiseFloor {
              // 只在非说话段更新本底：安静时快速下探，底噪升高时缓慢上浮。
              self.noiseFloor = self.noiseFloor * 0.9 + value * 0.1
            } else {
              self.noiseFloor = min(0.03, self.noiseFloor * 0.99 + value * 0.01)
            }
          }
        },
        interrupted: {
          Task { @MainActor in
            guard self.captureID == expectedCapture else { return }
            self.pauseAfterFailure("麦克风恢复失败，采集已暂停。请检查输入设备后继续录音。")
          }
        },
        fail: {
          Task { @MainActor in
            guard self.captureID == expectedCapture else { return }
            self.pauseAfterFailure("写入录音失败，采集已暂停。请检查磁盘空间并核对录音。")
          }
        })
    } catch {
      record("engine_start_failed", code: (error as NSError).code)
      audio = nil
      bufferedStart = nil
      relay.finish()
      self.key = ""
      state = .paused
      onState(state)
      throw error
    }
    state = .recording
    record("local_recording")
    onState(state)
    self.keyProvider = keyProvider
    loadCredentials()
  }
  private func pauseAfterFailure(_ reason: String) {
    guard state == .recording else { return }
    record("capture_failed")
    do {
      try stop(pause: true)
      onCaptureFailure(reason)
    } catch {
      onCaptureFailure("录音文件未能完成保存。请检查磁盘空间，再尝试恢复中断录音。")
    }
  }
  var unconfirmedTail: Range<Double>? {
    guard state == .finishing, let end = stoppedAt, end > coveredThrough else { return nil }
    return coveredThrough..<end
  }
  private func reportGap(through end: Double) {
    guard end > coveredThrough else { return }
    onGap(coveredThrough, end)
    coveredThrough = end
  }
  private func loadCredentials() {
    guard let keyProvider = keyProvider else { return }
    let expectedCapture = captureID
    credentialsWatchdog?.cancel()
    publish(.credentials, "本地录音继续，正在读取识别服务凭据…")
    credentialsTask = Task {
      let secret = await keyProvider()
      guard !Task.isCancelled, self.captureID == expectedCapture, self.state == .recording else {
        return
      }
      self.credentialsWatchdog?.cancel()
      self.key = secret
      if !secret.isEmpty {
        self.keyProvider = nil
        self.record("credentials_ready")
      }
      self.connect()
    }
    credentialsWatchdog = Task {
      try? await Task.sleep(nanoseconds: 6_000_000_000)
      guard !Task.isCancelled, self.captureID == expectedCapture, self.state == .recording,
        self.health.phase == .credentials else { return }
      self.record("credentials_waiting")
      self.publish(
        .credentials, "正在读取钥匙串中的语音密钥，本地录音继续。可点「重新连接识别」重试")
    }
  }
  private func publish(_ phase: VTRecognitionHealth.Phase, _ detail: String) {
    health.phase = phase
    health.detail = detail
    health.attempt = retryCount
    onHealth(health)
    onStatus(detail)
  }
  private func connect() {
    guard state == .recording else { return }
    guard !key.isEmpty else {
      record("credentials_unavailable")
      bufferedStart = nil
      relay.finish()
      publish(.offline, "未能读取语音密钥，本地录音继续。可重新连接，或结束后检查设置再补转写")
      return
    }
    let selected: SpeechProfile
    do { selected = try profile.validated() } catch {
      bufferedStart = nil
      relay.finish()
      publish(.offline, "语音配置无效；本地录音继续，请结束后检查设置")
      return
    }
    let stream: AsyncStream<Data>
    let connectionOffset: Double
    if let initial = bufferedStart, initial.1 == sessionID {
      stream = initial.0
      connectionOffset = initial.2
      bufferedStart = nil
    } else {
      bufferedStart = nil
      sessionID = UUID().uuidString
      connectionOffset = offset + duration
      var continuation: AsyncStream<Data>.Continuation!
      stream = AsyncStream<Data>(bufferingPolicy: .bufferingOldest(160)) { continuation = $0 }
      relay.install(continuation, token: sessionID)
      reportGap(through: connectionOffset)
    }
    let expected = sessionID
    ids = []
    latestPartial = ""
    var request = URLRequest(url: URL(string: "wss://\(selected.host)/api-ws/v1/inference")!)
    request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
    request.setValue(selected.workspace, forHTTPHeaderField: "X-DashScope-WorkSpace")
    let socket = makeSocket(request)
    ws = socket
    socket.resume()
    health.connectedAt = nil
    health.lastResult = nil
    health.lastFinal = nil
    health.lastVoice = nil
    health.voiceSince = nil
    publish(.connecting, "本地录音已开始，正在连接实时识别…")
    watchdog = Task {
      try? await Task.sleep(nanoseconds: 20_000_000_000)
      if !Task.isCancelled, self.sessionID == expected {
        self.record("recognition_timeout", code: -1001)
        self.connectionFailed("识别连接超时", retry: true)
      }
    }
    receiveTask = Task {
      do {
        var parameters: [String: Any] = [
          "max_sentence_silence": selected.sentenceSilence ?? 800,
          "multi_threshold_mode_enabled": true,
        ]
        if selected.quietSpeech == true { parameters["speech_noise_threshold"] = -0.1 }
        try await socket.send(
          .string(
            String(
              decoding: Wire.json(
                Wire.command(
                  "run-task", id: expected, model: selected.realtimeModel, parameters: parameters)),
              as: UTF8.self)))
        while !Task.isCancelled {
          let message = try await socket.receive()
          let data: Data
          switch message {
          case .data(let d): data = d
          case .string(let s): data = Data(s.utf8)
          @unknown default: continue
          }
          guard self.sessionID == expected else { return }
          let obj = try Wire.object(data)
          let header = obj["header"] as? [String: Any] ?? [:]
          if let id = header["task_id"] as? String, id != expected { continue }
          switch header["event"] as? String {
          case "task-started":
            guard self.health.connectedAt == nil else { continue }
            self.health.connectedAt = self.now()
            self.record("recognition_connected")
            self.sendTask = Task {
              do {
                for await bytes in stream {
                  try Task.checkCancellation()
                  try await socket.send(.data(bytes))
                }
                guard self.sessionID == expected else { return }
                try await socket.send(
                  .string(
                    String(
                      decoding: Wire.json(Wire.command("finish-task", id: expected)), as: UTF8.self)
                  ))
              } catch {
                if !Task.isCancelled, self.sessionID == expected {
                  self.record("recognition_send_error", code: (error as NSError).code)
                  self.connectionFailed("实时发送中断", retry: true)
                }
              }
            }
            // 收尾期间仍要发送缓冲和结束命令，但不能撤销 stop 设置的超时。
            guard self.state == .recording else { continue }
            self.watchdog?.cancel()
            self.publish(.live, "实时识别已连接；轻声时可在设置中调整灵敏度")
            self.watchdog = Task {
              while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if !Task.isCancelled, self.sessionID == expected { self.checkHealth() }
              }
            }
            // 服务端可能半开连接：定期 ping，既能保活，也能发现“界面仍在线、实际已无响应”。
            self.pingTask = Task {
              while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                if Task.isCancelled || self.sessionID != expected { return }
                socket.ping { alive in
                  Task { @MainActor in
                    guard !alive, self.sessionID == expected, self.state == .recording else {
                      return
                    }
                    self.record("recognition_ping_failed")
                    self.connectionFailed("识别连接无响应", retry: true)
                  }
                }
              }
            }
          case "result-generated":
            if let payload = obj["payload"] as? [String: Any],
              let output = payload["output"] as? [String: Any],
              let row = output["sentence"] as? [String: Any],
              let sentence = Wire.sentence(row, offset: connectionOffset)
            {
              let final = row["sentence_end"] as? Bool == true
              // 服务若省略句号或时间，旧去重键会让后续整句全部被丢弃；把文字也纳入键。
              let id = "\(row["sentence_id"] ?? "")-\(row["begin_time"] ?? 0)-\(sentence.text)"
              if !self.trace.events.contains(where: { $0.stage == "first_text" }) {
                self.record("first_text")
              }
              self.health.lastResult = self.now()
              if final {
                self.health.lastFinal = self.health.lastResult
                let recordedEnd = self.stoppedAt ?? (self.offset + self.duration)
                self.coveredThrough = max(self.coveredThrough, min(sentence.end, recordedEnd))
                // 完成整句才说明结果流真正恢复；只有中间结果时仍需保留重试预算。
                self.retryCount = 0
              }
              self.onHealth(self.health)
              if !final || self.ids.insert(id).inserted {
                self.latestPartial = final ? "" : sentence.text
                self.onSentence(sentence, final, expected)
              }
            }
          case "task-finished":
            // 只有主动结束（暂停或结束录音）才是正常收尾；录音中由服务端结束任务则重建连接。
            if self.afterStop == nil, self.state == .recording {
              self.record("recognition_finished", code: 0)
              self.connectionFailed("识别服务结束了当前会话，正在重新连接", retry: true)
            } else {
              self.finishConnection(acknowledged: true)
            }
            return
          case "task-failed":
            let code = (header["error_code"] as? NSNumber)?.intValue ?? Int(
              header["error_code"] as? String ?? "") ?? 0
            self.record("recognition_rejected", code: code)
            self.connectionFailed("服务商拒绝识别任务，请检查地域、模型、额度和权限", retry: false)
            return
          default: break
          }
        }
      } catch {
        if !Task.isCancelled, self.sessionID == expected {
          let code = (error as NSError).code
          self.record("recognition_connection_error", code: code)
          let reason: String
          switch code {
          case NSURLErrorSecureConnectionFailed:
            reason = "与实时识别服务的加密连接被中断（网络或代理不稳定），已自动重试"
          case NSURLErrorNotConnectedToInternet:
            reason = "网络已断开，恢复后会自动重连"
          default:
            reason = "实时识别连接中断"
          }
          self.connectionFailed(reason, retry: true)
        }
      }
    }
  }
  func checkHealth() {
    guard state == .recording else { return }
    let current = now()
    // 稳定在线超过一分钟的静默连接同样视为健康，避免整场会议累计消耗重试预算。
    if health.phase == .live, health.lastVoice == nil, let opened = health.connectedAt,
      current.timeIntervalSince(opened) >= 60
    {
      retryCount = 0
    }
    if health.stalled(at: current) {
      record("recognition_stalled")
      connectionFailed("持续检测到声音，但30秒没有返回文字", retry: true)
      return
    }
    if health.stalledWithoutFinal(at: current) {
      record("recognition_stalled")
      connectionFailed("持续检测到声音，但两分钟没有完成整句", retry: true)
    }
  }
  func networkRestored() {
    guard state == .recording, health.phase == .offline, waitingForNetwork else { return }
    reconnect()
  }
  func reconnect() {
    guard state == .recording else { return }
    retryTask?.cancel()
    preserveDraft()
    closeSocket()
    retryCount = 0
    waitingForNetwork = false
    if health.phase == .credentials {
      credentialsTask?.cancel()
      credentialsWatchdog?.cancel()
      loadCredentials()
    } else if key.isEmpty {
      loadCredentials()
    } else {
      connect()
    }
  }
  private func preserveDraft() {
    if !latestPartial.isEmpty {
      onDraft(VTDraft(id: sessionID, text: latestPartial))
      latestPartial = ""
    }
  }
  func connectionFailed(_ reason: String, retry: Bool) {
    preserveDraft()
    let liveFor = health.connectedAt.map { now().timeIntervalSince($0) } ?? 0
    closeSocket()
    guard state == .recording else {
      finishConnection()
      return
    }
    // 一场会里掉线几次不代表服务不可用：刚断的是稳定工作过的连接时再给一轮预算，
    // 否则长会议一次抖动就会耗尽预算，此后整场只剩本地录音。
    if retry, retryCount >= 3, liveFor >= 30 {
      record("recognition_refill")
      retryCount = 0
    }
    guard retry, retryCount < 3 else {
      waitingForNetwork = retry
      record("recognition_offline", code: retryCount)
      publish(.offline, reason + "；本地录音继续，可重连或会后补转写")
      return
    }
    retryCount += 1
    let delay: UInt64 = retryCount == 1 ? 1 : retryCount == 2 ? 3 : 8
    record("recognition_retry", code: Int(delay))
    publish(.retrying, reason + "；\(delay)秒后第\(retryCount)次重连，本地录音继续。中断片段待补转写")
    retryTask = Task {
      try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
      if !Task.isCancelled, self.state == .recording { self.connect() }
    }
  }
  func stop(pause: Bool = false) throws {
    guard state == .recording else { return }
    retryTask?.cancel()
    credentialsTask?.cancel()
    credentialsWatchdog?.cancel()
    keyProvider = nil
    pingTask?.cancel()
    bufferedStart = nil
    record(pause ? "audio_paused" : "audio_stopped")
    state = .finishing
    afterStop = pause ? .paused : .ended
    onState(state)
    do {
      guard let (url, duration) = try audio?.stop() else {
        throw AppError("未找到当前录音文件")
      }
      stoppedAt = offset + duration
      onAudio(VTAudio(path: url.path, offset: offset, duration: duration))
      audio = nil
      onLevel(0)
      relay.finish()
      if ws == nil {
        finishConnection()
        return
      }
      let expected = sessionID
      watchdog?.cancel()
      watchdog = Task {
        try? await Task.sleep(nanoseconds: 10_000_000_000)
        if !Task.isCancelled, self.sessionID == expected { self.finishConnection() }
      }
    } catch {
      record("capture_failed")
      audio = nil
      captureID = ""
      onLevel(0)
      state = .paused
      afterStop = nil
      preserveDraft()
      closeSocket()
      key = ""
      onState(state)
      throw error
    }
  }
  private func finishConnection(acknowledged: Bool = false) {
    if let end = stoppedAt, !acknowledged || !latestPartial.isEmpty
      || (health.lastFinal == nil && health.lastVoice != nil) {
      reportGap(through: end)
    }
    preserveDraft()
    closeSocket()
    if let next = afterStop {
      afterStop = nil
      state = next
      key = ""
      captureID = ""
      publish(.ended, "识别已结束")
      onState(state)
    } else if state == .recording {
      publish(.offline, "识别连接已结束，本地录音继续；可点击重新连接")
    }
  }
  private func closeSocket() {
    watchdog?.cancel()
    pingTask?.cancel()
    pingTask = nil
    relay.finish()
    ws?.close()
    ws = nil
    receiveTask?.cancel()
    receiveTask = nil
    sendTask?.cancel()
    sendTask = nil
    sessionID = UUID().uuidString
  }
}
