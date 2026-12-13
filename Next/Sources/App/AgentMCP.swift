import Foundation

enum VTAgentMCP {
  static func run(access: VTAgentAccess) {
    typealias Object = [String: Any]
    let token = ProcessInfo.processInfo.environment["VOICETRACE_KEY"] ?? ""
    func reply(_ id: Any, result: Any? = nil, error: Object? = nil) {
      var message: Object = ["jsonrpc": "2.0", "id": id]
      message["result"] = result
      message["error"] = error
      if var bytes = try? JSONSerialization.data(withJSONObject: message) {
        bytes.append(10)
        FileHandle.standardOutput.write(bytes)
      }
    }
    while let line = readLine() {
      guard let request = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? Object else {
        reply(NSNull(), error: ["code": -32700, "message": "Invalid JSON"]); continue
      }
      guard let id = request["id"] else { continue }
      let params = request["params"] as? Object ?? [:]
      switch request["method"] as? String {
      case "initialize":
        let requested = params["protocolVersion"] as? String ?? ""
        let version = ["2024-11-05", "2025-03-26", "2025-06-18"].contains(requested) ? requested : "2025-06-18"
        reply(id, result: ["protocolVersion": version, "capabilities": ["tools": [:]],
          "serverInfo": ["name": "VoiceTrace", "version": "1.0"]])
      case "ping": reply(id, result: Object())
      case "tools/list":
        do {
          let grant = try access.authorize(token)
          let tools = VTAgentPart.allCases.filter { grant.parts.contains($0) }.map { part -> Object in
            let props: Object = part == .transcript ? ["offset": ["type": "integer", "minimum": 0]] : [:]
            return ["name": "read_" + part.rawValue, "description": "读取此会议的" + part.label
              + (part == .transcript ? "。每次最多100段，使用 next_offset 继续。" : "。"),
              "inputSchema": ["type": "object", "properties": props, "additionalProperties": false] as Object]
          }
          reply(id, result: ["tools": tools])
        } catch { reply(id, error: ["code": -32001, "message": VTAgentError.invalidKey.message]) }
      case "tools/call":
        guard let part = VTAgentPart.allCases.first(where: { "read_" + $0.rawValue == params["name"] as? String }) else {
          reply(id, error: ["code": -32602, "message": "Unknown tool"]); continue
        }
        do {
          let args = params["arguments"] as? Object ?? [:]
          guard args.keys.allSatisfy({ $0 == "offset" && part == .transcript }),
            args["offset"] == nil || args["offset"] is Int else { throw VTAgentError.badRequest }
          let data = try access.read(token, part: part, offset: args["offset"] as? Int ?? 0)
          reply(id, result: ["content": [["type": "text", "text": String(decoding: data, as: UTF8.self)]]])
        } catch {
          reply(id, result: ["isError": true, "content": [["type": "text", "text": ((error as? VTAgentError) ?? .internalFailure).message]]] as Object)
        }
      default: reply(id, error: ["code": -32601, "message": "Method not found"])
      }
    }
  }
}
