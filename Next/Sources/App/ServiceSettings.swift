import Foundation

extension SettingsFile {
  func configured(speech: SpeechProfile, text: TextProfile, shared: Bool) throws -> Self {
    var updated = self
    updated.upsert(try speech.validated())
    if !shared { updated.upsert(try text.validated()) }
    updated.sharedBailian = shared
    return updated
  }

  // 共享模式只从已校验的百炼空间生成地址，保留独立配置供切回时使用。
  var meetingText: TextProfile {
    guard sharedBailian == true else { return activeText }
    let speech = try? activeSpeech.validated()
    let base = speech.map { "https://\($0.host)/compatible-mode/v1" } ?? ""
    return TextProfile(
      id: activeSpeech.id, name: "百炼千问", provider: "compatible", baseURL: base, model: "qwen-plus")
  }
  var meetingAccount: String {
    sharedBailian == true ? activeSpeech.keyAccount : activeText.keyAccount
  }
  var services: ServiceConfig { ServiceConfig(speech: activeSpeech, text: meetingText) }
  func analysisConfig(jsonMode: Bool) -> VTModelConfig {
    let text = meetingText
    return VTModelConfig(
      baseURL: text.baseURL, model: text.model, jsonMode: sharedBailian == true || jsonMode)
  }

  func saveKeys(speechKey: String, textKey: String, write: (String, String) throws -> Void) throws {
    let speech = speechKey.trimmingCharacters(in: .whitespacesAndNewlines)
    let text = textKey.trimmingCharacters(in: .whitespacesAndNewlines)
    if !speech.isEmpty { try write(activeSpeech.keyAccount, speech) }
    if sharedBailian != true && !text.isEmpty { try write(activeText.keyAccount, text) }
  }
}

extension VTModelClient {
  static func send(_ request: URLRequest) async throws -> (Data, Int) {
    let (data, response) = try await Network.shared.session.data(for: request)
    return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
  }
}

enum VTServiceCheck: String, CaseIterable {
  case speech = "识别连接"
  case minutes = "会议纪要"
  case graph = "观点图"
  case chat = "AI 问答"
}

extension VTWorkspace {
  // 只测试表单快照，不保存密钥、不切换会议、不使用当前会议内容。
  func checkServices(
    _ draft: SettingsFile, speechKey: String, textKey: String, jsonMode: Bool,
    handshake: (Cloud, String) async throws -> String = { try await $0.testSpeech(key: $1) },
    report: (VTServiceCheck, String) -> Void
  ) async {
    let cloud = Cloud(config: draft.services)
    var speech = speechKey.trimmingCharacters(in: .whitespacesAndNewlines)
    if speech.isEmpty { speech = await credentialReader(draft.activeSpeech.keyAccount) }
    guard !Task.isCancelled else { return }
    do {
      _ = try await handshake(cloud, speech)
      report(.speech, "")
    } catch {
      report(.speech, (error as? AppError)?.message ?? "语音连接失败，请检查网络、地域和密钥")
    }
    guard !Task.isCancelled else { return }
    var key = speech
    if draft.sharedBailian != true {
      key = textKey.trimmingCharacters(in: .whitespacesAndNewlines)
      if key.isEmpty { key = await credentialReader(draft.meetingAccount) }
    }
    guard !Task.isCancelled else { return }
    guard !key.isEmpty else {
      for item in [VTServiceCheck.minutes, .graph, .chat] { report(item, "请填写 API Key 或检查钥匙串权限") }
      return
    }
    let fixture = VTFixture.source()
    let config = draft.analysisConfig(jsonMode: jsonMode)
    do {
      let raw = try await VTModelClient.request(document: fixture, config: config, key: key) { request in
        let (data, status) = try await VTModelClient.send(request)
        // 不在设置面板中回显服务商的原始错误内容。
        return ((200...299).contains(status) ? data : Data(), status)
      }
      let result = try VTAnalyzer.ingest(raw, document: fixture, model: config.model)
      for (check, section) in [(VTServiceCheck.minutes, VTSection.minutes), (.graph, .graph)] {
        let state = result.states[section.rawValue]
        report(check, state?.phase == .ready ? "" : state?.message ?? "未通过格式校验")
      }
    } catch {
      let message = (error as? VTError)?.localizedDescription ?? "整理请求失败，请检查网络或模型权限"
      report(.minutes, message)
      report(.graph, message)
    }
    guard !Task.isCancelled else { return }
    do {
      _ = try await cloud.testText(key: key)
      report(.chat, "")
    } catch {
      report(.chat, (error as? AppError)?.message ?? "问答请求失败，请检查网络或模型权限")
    }
  }
}
