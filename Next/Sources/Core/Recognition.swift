import Foundation

struct VTRecognitionHealth: Equatable {
  enum Phase: String {
    case idle = "未连接"
    case credentials = "读取服务凭据"
    case connecting = "连接中"
    case live = "实时识别中"
    case retrying = "正在重连"
    case offline = "仅本地录音"
    case ended = "识别已结束"
  }
  var phase: Phase = .idle
  var detail = ""
  var connectedAt: Date?
  var lastResult: Date?
  var lastFinal: Date?
  var lastVoice: Date?
  var voiceSince: Date?
  var attempt = 0
  /// 只有近期确实检测到声音才判定掉线，避免把正常静默误判为连接失效。
  private func hasRecentVoice(at now: Date) -> Bool {
    guard let voice = lastVoice else { return false }
    return now.timeIntervalSince(voice) < 8
  }
  // 长静默后的首次开口从头计时，已有回字时从更晚的时间点算起。
  private func startPoint(_ last: Date?, _ connected: Date) -> Date {
    max(last ?? connected, voiceSince ?? connected)
  }
  /// 有声音但连续30秒没有任何回字：连接可能已静默失效。
  func stalled(at now: Date) -> Bool {
    guard phase == .live, let connected = connectedAt, hasRecentVoice(at: now) else {
      return false
    }
    return now.timeIntervalSince(startPoint(lastResult, connected)) >= 30
  }
  /// 只收到中间结果、长时间没有整句：服务端断句或结果流可能已卡住。
  func stalledWithoutFinal(at now: Date) -> Bool {
    guard phase == .live, let connected = connectedAt, hasRecentVoice(at: now) else {
      return false
    }
    return now.timeIntervalSince(startPoint(lastFinal, connected)) >= 120
  }
}
struct VTDraft: Codable, Identifiable, Equatable {
  var id: String
  var text: String
}

/// 音频线程只将数据交给当前连接；重连后不能继续向已关闭的连接发送。
final class VTPCMRelay {
  private let lock = NSLock()
  private var sink: AsyncStream<Data>.Continuation?
  private var token = ""
  func install(_ next: AsyncStream<Data>.Continuation, token: String) {
    lock.lock()
    let old = sink
    sink = next
    self.token = token
    lock.unlock()
    old?.finish()
  }
  func push(_ data: Data) -> String? {
    lock.lock()
    defer { lock.unlock() }
    if let sink = sink, case .dropped = sink.yield(data) { return token }
    return nil
  }
  func finish() {
    lock.lock()
    let old = sink
    sink = nil
    token = ""
    lock.unlock()
    old?.finish()
  }
}
