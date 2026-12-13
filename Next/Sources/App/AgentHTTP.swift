import Foundation
import Combine
import Network

// 只在本机回环地址提供 HTTP。跨机器使用需要由用户配置 HTTPS 网关。
// 界面操作和 Network 回调均使用主队列；资料读取在独立串行队列上执行。
final class VTAgentHTTP: ObservableObject {
  static let shared = VTAgentHTTP()
  static let base = "http://127.0.0.1:48327/v1/meeting"
  @Published private(set) var status = "已关闭"
  @Published private(set) var started = false
  private var listener: NWListener?
  private var clients: [UUID: NWConnection] = [:]
  private let reads = DispatchQueue(label: "voicetrace.agent.reader", qos: .utility)

  func start(root: URL) {
    guard listener == nil else { return }
    do {
      let parameters = NWParameters.tcp
      parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: 48327)
      let server = try NWListener(using: parameters)
      listener = server
      started = true
      status = "正在启动"
      server.stateUpdateHandler = { [weak self, weak server] state in
        guard let self, let server, self.listener === server else { return }
        switch state {
        case .ready: self.status = "正在本机监听"
        case .failed: self.stop(); self.status = "启动失败，请检查端口 48327 是否被占用"
        default: break
        }
      }
      server.newConnectionHandler = { [weak self, weak server] connection in
        guard let self, self.listener === server, self.started, self.clients.count < 32 else { connection.cancel(); return }
        let id = UUID()
        self.clients[id] = connection
        connection.start(queue: .main)
        self.receive(id, received: Data(), access: VTAgentAccess(root: root))
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in self?.close(id) }
      }
      server.start(queue: .main)
    } catch { stop(); status = "无法启动本机 HTTP" }
  }
  func stop() {
    listener?.cancel()
    listener = nil
    for c in clients.values { c.cancel() }
    clients.removeAll()
    started = false
    status = "已关闭"
  }
  private func close(_ id: UUID) { clients.removeValue(forKey: id)?.cancel() }
  private func receive(_ id: UUID, received: Data, access: VTAgentAccess) {
    guard let c = clients[id] else { return }
    c.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] bytes, _, ended, error in
      guard let self, let bytes, error == nil, self.clients[id] != nil else { self?.close(id); return }
      let data = received + bytes
      guard data.count <= 8192 else { self.close(id); return }
      guard let end = data.range(of: Data("\r\n\r\n".utf8)) else {
        if ended { self.close(id) } else { self.receive(id, received: data, access: access) }; return
      }
      let header = String(decoding: data[..<end.lowerBound], as: UTF8.self)
      self.reads.async {
        let (status, body) = Self.route(header, access)
        var response = Data("HTTP/1.1 \(status)\r\nContent-Type: application/json; charset=utf-8\r\nCache-Control: no-store\r\nConnection: close\r\nContent-Length: \(body.count)\r\n\r\n".utf8)
        response.append(body)
        let payload = response
        DispatchQueue.main.async { [weak self] in
          self?.clients[id]?.send(content: payload, completion: .contentProcessed { _ in self?.close(id) })
        }
      }
    }
  }

  static func route(_ header: String, _ access: VTAgentAccess) -> (String, Data) {
    let lines = header.components(separatedBy: "\r\n")
    let first = lines.first?.split(separator: " ") ?? []
    do {
      guard first.count == 3 else { throw VTAgentError.badRequest }
      if first[0] != "GET" { return ("405 Method Not Allowed", Data(#"{"error":"只支持 GET"}"#.utf8)) }
      var keys: [String] = []
      for line in lines.dropFirst() {
        let parts = line.split(separator: ":", maxSplits: 1)
        guard parts.count == 2 else { throw VTAgentError.badRequest }
        if parts[0].lowercased() == "authorization" {
          let auth = parts[1].split(whereSeparator: { $0 == " " || $0 == "\t" })
          guard auth.count == 2, auth[0].lowercased() == "bearer" else { throw VTAgentError.invalidKey }
          keys.append(String(auth[1]))
        }
      }
      guard keys.count == 1 else { throw VTAgentError.invalidKey }
      guard let url = URLComponents(string: String(first[1])), url.host == nil,
        let part = VTAgentPart.allCases.first(where: { url.path == "/v1/meeting/" + $0.rawValue }) else { throw VTAgentError.unavailable }
      let q = url.queryItems ?? []
      var offset = 0
      if !q.isEmpty {
        guard q.count == 1, part == .transcript, q[0].name == "offset", let n = Int(q[0].value ?? "") else { throw VTAgentError.badRequest }
        offset = n
      }
      return ("200 OK", try access.read(keys[0], part: part, offset: offset))
    } catch {
      let e = (error as? VTAgentError) ?? .internalFailure
      return ("\(e.rawValue) Error", (try? JSONSerialization.data(withJSONObject: ["error": e.message])) ?? Data())
    }
  }
}
