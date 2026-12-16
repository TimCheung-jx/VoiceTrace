import Foundation
import Network

@main struct AgentChecks {
  @MainActor static func main() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let repo = try VTRepository(root: root)
    var doc = VTFixture.source()
    doc.notes = "private-notes-canary"
    let raw = try String(contentsOfFile: "Next/Fixtures/response.json", encoding: .utf8)
    doc.analysis = try VTAnalyzer.ingest(raw, document: doc, model: "fixture")
    doc.utterances += (1...106).map { VTUtterance(id: "extra-\($0)", start:0,end:0,speakerID:nil,text:"fixture") }
    try repo.save(doc)
    let access = VTAgentAccess(root: root)
    let one = try access.issue(meeting: doc.id, name: "summary-only", parts: [.minutes])
    let all = try access.issue(meeting: doc.id, name: "personal", parts: Set(VTAgentPart.allCases))
    let base = "GET /v1/meeting/"
    func get(_ path: String, _ token: String) -> (String, Data) {
      VTAgentHTTP.route(base + path + " HTTP/1.1\r\nAuthorization: Bearer " + token, access)
    }
    precondition(get("transcript", one).0.hasPrefix("403"))
    precondition(get("minutes", "missing").0.hasPrefix("401"))
    precondition(get("transcript?offset=-1", all).0.hasPrefix("400"))
    for part in VTAgentPart.allCases {
      let (status, data) = get(part.rawValue, all)
      precondition(status.hasPrefix("200") && !String(decoding:data,as:UTF8.self).contains("private-notes-canary"))
    }
    let page = try JSONSerialization.jsonObject(with: get("transcript?offset=100", all).1) as! [String:Any]
    precondition((page["items"] as! [Any]).count == doc.utterances.count - 100 && page["next_offset"] is NSNull)
    let first = try access.authorize(one)
    try access.revoke(first)
    precondition(get("minutes", one).0.hasPrefix("401") && get("minutes", all).0.hasPrefix("200"))
    doc.title = "新的会议名称"; try repo.save(doc)
    precondition(String(decoding:get("mindmap", all).1,as:UTF8.self).contains(doc.title))
    let other = VTDocument(); try repo.save(other)
    precondition(get("minutes?meeting_id=" + other.id, all).0.hasPrefix("400"))
    if CommandLine.arguments.contains("--network") {
      let server = VTAgentHTTP.shared
      server.start(root: root)
      defer { server.stop() }
      for _ in 0..<60 where server.status == "正在启动" { try await Task.sleep(nanoseconds: 50_000_000) }
      precondition(server.status == "正在本机监听", "测试监听失败")
      var req = URLRequest(url: URL(string: VTAgentHTTP.base + "/minutes")!)
      req.setValue("Bearer " + all, forHTTPHeaderField:"Authorization")
      let (data, reply) = try await URLSession.shared.data(for:req)
      precondition((reply as! HTTPURLResponse).statusCode == 200 && String(decoding:data,as:UTF8.self).contains(doc.title))
    }
    if let i = CommandLine.arguments.firstIndex(of: "--mcp") {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: CommandLine.arguments[i+1])
      process.arguments = ["--agent-mcp"]
      process.environment = ["VTNEXT_DATA": root.path, "VOICETRACE_KEY": all]
      let input = Pipe(), output = Pipe()
      process.standardInput = input; process.standardOutput = output
      try process.run()
      let lines = [
        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#,
        #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
        #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
        #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"read_mindmap","arguments":{}}}"#,
        #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"read_transcript","arguments":{"offset":100}}}"#,
        #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"read_minutes","arguments":{}}}"#
      ]
      input.fileHandleForWriting.write(Data((lines.joined(separator:"\n") + "\n").utf8))
      try input.fileHandleForWriting.close()
      let bytes = output.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()
      let replies = try bytes.split(separator:10).map { try JSONSerialization.jsonObject(with:Data($0)) as! [String:Any] }
      precondition(process.terminationStatus == 0 && replies.count == 5)
      let tools = (replies[1]["result"] as! [String:Any])["tools"] as! [[String:Any]]
      precondition(Set(tools.compactMap { $0["name"] as? String }) == ["read_mindmap","read_transcript","read_minutes"])
      func payload(_ index: Int) throws -> [String: Any] {
        let result = (replies[index]["result"] as! [String:Any])["content"] as! [[String:Any]]
        let text = result[0]["text"] as! String
        precondition(!text.contains("private-notes-canary"))
        let value = try JSONSerialization.jsonObject(with:Data(text.utf8)) as! [String:Any]
        precondition(value["meeting_id"] as? String == doc.id)
        return value
      }
      let graph = try payload(2)["graph"] as! [String:Any]
      precondition((graph["nodes"] as! [Any]).count == 9 && (graph["edges"] as! [Any]).count == 7)
      let transcript = try payload(3)
      precondition((transcript["items"] as! [Any]).count == doc.utterances.count - 100)
      let minutes = try payload(4)
      precondition((minutes["items"] as! [Any]).count == doc.analysis.minutes.count && !doc.analysis.minutes.isEmpty)
      print("PASS: 打包应用 MCP 读取观点图、分页原文和纪要，内容限于已授权的虚构会议。")
    }
    doc.trashed = true; try repo.save(doc)
    precondition(get("minutes", all).0.hasPrefix("404"))
    print("PASS: 单会议授权、三类数据、分页、权限拒绝、撤销、最近删除；可选本机 HTTP 和打包 MCP 验证通过。")
  }
}
