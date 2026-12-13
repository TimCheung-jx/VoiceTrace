import CryptoKit
import Foundation
import Security

enum VTAgentPart: String, Codable, CaseIterable {
  case transcript, minutes, mindmap
  var label: String {
    switch self { case .transcript: return "原文"; case .minutes: return "会议纪要"; case .mindmap: return "思维导图" }
  }
}

struct VTAgentGrant: Codable, Identifiable {
  let id: String
  let meeting: String
  let parts: Set<VTAgentPart>
  let name: String
  let created: Date
}

enum VTAgentError: Int, Error {
  case invalidKey = 401, forbidden = 403, unavailable = 404, badRequest = 400, internalFailure = 500
  var message: String {
    switch self {
    case .invalidKey: return "Key 无效或已撤销"
    case .forbidden: return "此 Key 未获该项授权"
    case .unavailable: return "会议或接口不可用"
    case .badRequest: return "参数无效"
    case .internalFailure: return "读取会议资料失败"
    }
  }
}
struct VTAgentAccess {
  let root: URL
  private var directory: URL { root.appendingPathComponent("agent-grants", isDirectory: true) }
  private func digest(_ key: String) -> String {
    SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
  }
  func issue(meeting: String, name: String, parts: Set<VTAgentPart>) throws -> String {
    guard !parts.isEmpty else { throw VTAgentError.badRequest }
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw VTAgentError.internalFailure }
    let key = "vt_" + bytes.map { String(format: "%02x", $0) }.joined()
    let grant = VTAgentGrant(id: digest(key), meeting: meeting, parts: parts, name: name, created: Date())
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    try JSONEncoder().encode(grant).write(to: directory.appendingPathComponent(grant.id), options: .atomic)
    return key
  }
  func grants(meeting: String) throws -> [VTAgentGrant] {
    guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
    return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
      options: .skipsHiddenFiles).map { try JSONDecoder().decode(VTAgentGrant.self, from: Data(contentsOf: $0)) }
      .filter { $0.meeting == meeting }.sorted { $0.created > $1.created }
  }
  func revoke(_ grant: VTAgentGrant) throws {
    guard grant.id.count == 64, grant.id.allSatisfy(\.isHexDigit) else { throw VTAgentError.badRequest }
    try FileManager.default.removeItem(at: directory.appendingPathComponent(grant.id))
  }
  func authorize(_ key: String) throws -> VTAgentGrant {
    guard key.count == 67, key.hasPrefix("vt_"), let data = try? Data(contentsOf: directory.appendingPathComponent(digest(key))),
      let grant = try? JSONDecoder().decode(VTAgentGrant.self, from: data) else { throw VTAgentError.invalidKey }
    return grant
  }
  func read(_ key: String, part: VTAgentPart, offset: Int = 0) throws -> Data {
    let grant = try authorize(key)
    guard grant.parts.contains(part) else { throw VTAgentError.forbidden }
    guard offset >= 0, part == .transcript || offset == 0 else { throw VTAgentError.badRequest }
    let repository = try VTRepository(root: root, readOnly: true)
    guard let doc = try repository.load(grant.meeting), !doc.trashed else { throw VTAgentError.unavailable }
    var output: [String: Any] = ["meeting_id": doc.id, "title": doc.title, "resource": part.rawValue]
    func json<T: Encodable>(_ value: T) throws -> Any {
      try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }
    switch part {
    case .transcript:
      guard offset <= doc.utterances.count else { throw VTAgentError.badRequest }
      let end = offset + min(100, doc.utterances.count - offset)
      output["timing"] = doc.timing
      output["items"] = doc.utterances[offset..<end].enumerated().map { n, row -> [String: Any] in
        var item: [String: Any] = ["id": row.id, "speaker": doc.speaker(row.speakerID), "text": row.text,
          "paragraph": offset + n + 1]
        if doc.timing != "sequence" { item["start_seconds"] = row.start; item["end_seconds"] = row.end }
        return item
      }
      output["next_offset"] = end < doc.utterances.count ? end as Any : NSNull()
    case .minutes:
      output["items"] = try json(doc.analysis.minutes)
      output["chapters"] = try json(doc.analysis.chapters)
      output["status"] = doc.analysis.states["minutes"]?.phase.rawValue ?? "idle"
    case .mindmap:
      output["graph"] = try json(doc.analysis.graph)
      output["status"] = doc.analysis.states["graph"]?.phase.rawValue ?? "idle"
      output["speakers"] = try json(doc.speakers.filter { person in doc.analysis.graph.nodes.contains { $0.speakerID == person.id } })
    }
    return try JSONSerialization.data(withJSONObject: output, options: [.sortedKeys])
  }
}
