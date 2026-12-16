import Foundation

struct VTModelConfig {
  var baseURL: String
  var model: String
  var jsonMode: Bool
}
enum VTModelClient {
  typealias Transport = (URLRequest) async throws -> (Data, Int)
  static func request(
    document: VTDocument, config: VTModelConfig, key: String, transport: Transport
  ) async throws -> String {
    var base = config.baseURL
    while base.hasSuffix("/") { base.removeLast() }
    guard let url = URL(string: base + "/chat/completions"), url.scheme == "https", url.host != nil,
      url.user == nil, url.password == nil, url.query == nil, url.fragment == nil, !key.isEmpty
    else { throw VTError.message("整理服务地址或密钥未配置") }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.timeoutInterval = 120
    request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    var body: [String: Any] = [
      "model": config.model, "stream": false,
      "messages": [
        ["role": "system", "content": VTAnalyzer.prompt],
        ["role": "user", "content": try VTAnalyzer.source(document)],
      ],
    ]
    if config.jsonMode { body["response_format"] = ["type": "json_object"] }
    request.httpBody = try JSONSerialization.data(withJSONObject: body)
    let (data, status) = try await transport(request)
    guard (200...299).contains(status) else {
      switch status {
      case 413: throw VTError.truncated
      case 400, 422:
        if contextExceeded(data) { throw VTError.truncated }
        throw VTError.message("整理服务拒绝请求，请检查模型名称和 JSON 模式")
      case 401, 403:
        throw VTError.message("整理服务鉴权失败，请检查当前服务的密钥和权限")
      case 404:
        throw VTError.message("未找到整理服务，请检查服务地址和模型名称")
      case 429:
        throw VTError.transient("整理服务限流或额度不足")
      case 500...599:
        throw VTError.transient("整理服务暂时不可用（HTTP \(status)）")
      default:
        throw VTError.message("整理服务请求失败（HTTP \(status)），原有成果已保留")
      }
    }
    guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      let choices = obj["choices"] as? [[String: Any]], let choice = choices.first
    else { throw VTError.message("服务商返回格式不符合 Chat Completions 协议") }
    let finish = choice["finish_reason"] as? String
    if finish == "length" || finish == "max_tokens" {
      throw VTError.truncated
    }
    guard finish == nil || finish == "stop" else {
      throw VTError.message("模型未正常完成整理，已有成果已保留")
    }
    guard let message = choice["message"] as? [String: Any],
      let content = message["content"] as? String,
      !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { throw VTError.invalidOutput("模型返回了空内容，旧成果已保留") }
    return content
  }
  private static func contextExceeded(_ data: Data) -> Bool {
    guard let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
      return false
    }
    let error = (body["error"] as? [String: Any]) ?? body
    let detail = ["code", "type", "message"].compactMap { error[$0] as? String }
      .joined(separator: " ").lowercased()
    let markers = [
      "context_length_exceeded", "maximum context length", "context window",
      "input too long", "input length should be", "prompt is too long", "上下文长度超", "输入过长",
    ]
    return markers.contains { detail.contains($0) }
  }
}
