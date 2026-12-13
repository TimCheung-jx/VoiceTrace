import SwiftUI
import AppKit

struct VTAgentPanel: View {
  @ObservedObject var w: VTWorkspace
  @ObservedObject private var http = VTAgentHTTP.shared
  @Environment(\.dismiss) private var dismiss
  @State private var parts: Set<VTAgentPart> = [.minutes]
  @State private var name = ""
  @State private var key = ""
  @State private var issuedID: String?
  @State private var grants: [VTAgentGrant] = []
  @State private var note = ""
  private var access: VTAgentAccess { VTAgentAccess(root: w.root) }
  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack { Text("个人 Agent 授权").font(.title2.bold()); Spacer()
        Button("接入文件") {
          if let file = Bundle.main.url(forResource: "voicetrace.openapi", withExtension: "json") {
            NSWorkspace.shared.activateFileViewerSelecting([file])
          }
        }
        Button("完成") { dismiss() } }
      Text(w.document.title).font(.headline)
      TextField("Agent 名称，例如 Muse", text: $name)
      HStack {
        ForEach(VTAgentPart.allCases, id: \.self) { part in
          Toggle(part.label, isOn: Binding(get: { parts.contains(part) }, set: { enabled in
            if enabled { parts.insert(part) } else { parts.remove(part) }
          })).toggleStyle(.checkbox)
        }
        Spacer()
        Button("生成会议 Key") {
          do {
            guard !w.document.trashed, w.save(), try w.repository?.load(w.document.id) != nil else {
              note = "请先保存本场会议"; return
            }
            key = try access.issue(meeting: w.document.id, name: name.trimmingCharacters(in: .whitespacesAndNewlines), parts: parts)
            issuedID = try access.authorize(key).id
            reload()
            note = "请现在复制 Key 或 MCP 配置。关闭后可撤销并重新生成。"
          } catch { note = "生成失败，请检查本地资料库权限。" }
        }.disabled(parts.isEmpty || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || w.document.trashed)
      }
      if !key.isEmpty {
        HStack {
          Button("复制 Key") { copy(key) }
          Button("复制本机 MCP 配置") {
            guard let path = Bundle.main.executableURL?.path else { return }
            let config: [String: Any] = ["mcpServers": ["voicetrace": ["command": path, "args": ["--agent-mcp"], "env": ["VOICETRACE_KEY": key]]]]
            if let bytes = try? JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys]) {
              copy(String(decoding: bytes, as: UTF8.self))
            }
          }
        }
      }
      Text(note).font(.caption).foregroundStyle(.secondary)
      Divider()
      HStack {
        Text("本机 HTTP").font(.headline)
        Text(http.status).font(.caption)
        Spacer()
        Button(http.started ? "关闭 HTTP" : "启用 HTTP") {
          if http.started { http.stop() } else { http.start(root: w.root) }
        }
      }
      Text(VTAgentHTTP.base).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
      Text("向地址追加 /transcript、/minutes 或 /mindmap，用 Authorization: Bearer <Key> 读取 JSON。云端 Bot 需通过你配置的 HTTPS 网关连接。").font(.caption).foregroundStyle(.secondary)
      Divider()
      Text("本场会议的授权").font(.headline)
      ScrollView {
        VStack(alignment: .leading, spacing: 10) {
          ForEach(grants) { grant in
            HStack {
              VStack(alignment: .leading) {
                Text(grant.name)
                Text(VTAgentPart.allCases.filter { grant.parts.contains($0) }.map(\.label).joined(separator: " · ")).font(.caption)
              }
              Spacer()
              Button("撤销") {
                do {
                  try access.revoke(grant)
                  if issuedID == grant.id { key = ""; issuedID = nil }
                  reload()
                  note = "已撤销此 Key"
                } catch { note = "撤销失败，请重试" }
              }
            }
          }
          if grants.isEmpty { Text("尚未授权").foregroundStyle(.secondary) }
        }
      }.frame(height: 102)
    }.padding(24).frame(width: 550).onAppear { reload() }
  }
  private func reload() {
    do { grants = try access.grants(meeting: w.document.id) }
    catch { note = "无法读取授权列表" }
  }
  private func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
    note = "已复制，内容包含会议 Key，请仅交给受信任的 Agent。"
  }
}
