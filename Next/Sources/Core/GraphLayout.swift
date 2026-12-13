import CoreText
import Foundation

struct VTPlacement: Identifiable {
  let id: String
  let x, y, width, height: Double
  let column: Bool
  let parent: String?
  let tint: Int
  let lines: [String]
  var relations = ""
  var hex: String { String(format: "#%06X", tint) }

  func caption(_ node: VTNode, _ document: VTDocument) -> String {
    let by = node.speakerID.map { document.speaker($0) } ?? ""
    let time = document.sources(node.sourceIDs).first.map { document.timeLabel($0) } ?? ""
    return [relations.isEmpty ? node.kind.label : relations, by, time]
      .filter { !$0.isEmpty }.joined(separator: "   ·   ")
  }
}

struct VTLayout {
  var items: [VTPlacement]
  var width: Double
  var height: Double

  static func make(_ graph: VTGraph, collapsed: Set<String> = [], width: Double = 800) -> Self {
    let colors = [0x896500, 0x2164CC, 0x087A55, 0x794DAF, 0xB74935]
    let incoming = Dictionary(grouping: graph.edges, by: \.to)
    let outgoing = Dictionary(grouping: graph.edges, by: \.from)
    let nodes = Dictionary(graph.nodes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    let roots = graph.nodes.filter { incoming[$0.id] == nil }
    var placed: [VTPlacement] = []
    var seen = Set<String>()
    var cursor = 25.0
    let font = CTFontCreateWithName("PingFangSC-Semibold" as CFString, 15, nil)
    func place(_ node: VTNode, parent: String?, x: Double, maxWidth: Double, tint: Int,
      fullWidth: Bool, column: Bool = false) -> VTPlacement
    {
      let text = node.kind == .topic ? node.title : node.title + "：" + node.detail
      let string = NSAttributedString(string: text, attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): font
      ])
      let typesetter = CTTypesetterCreateWithAttributedString(string)
      let available = max(100, maxWidth - 48)
      var offset = 0
      var lines: [String] = []
      var longest = 0.0
      while offset < string.length {
        let length = CTTypesetterSuggestLineBreak(typesetter, offset, available)
        guard length > 0 else { break }
        let range = CFRange(location: offset, length: length)
        let line = CTTypesetterCreateLine(typesetter, range)
        longest = max(longest, CTLineGetTypographicBounds(line, nil, nil, nil))
        lines.append((text as NSString).substring(with: NSRange(location: offset, length: length))
          .trimmingCharacters(in: .newlines))
        offset += length
      }
      let topic = node.kind == .topic
      let w = fullWidth ? maxWidth : min(maxWidth, max(topic ? 100 : 250, ceil(longest) + 48))
      let h = Double(lines.count * 23 + (topic ? 17 : 45))
      return VTPlacement(id: node.id, x: x, y: cursor, width: w, height: h,
        column: column, parent: parent, tint: tint, lines: lines)
    }
    func visit(_ node: VTNode, parent: String?, depth: Int, tint: Int) {
      guard seen.insert(node.id).inserted else { return }
      let x = 26.0 + 36 * Double(min(depth, 6))
      let room = width - x - 26
      let children = collapsed.contains(node.id) ? [] : (outgoing[node.id] ?? []).compactMap { nodes[$0.to] }
      // 两个独立的末级要点可并排对照。侧栏打开后空间不足时恢复纵排。
      let pair = node.kind != .topic && room >= 550 && children.count == 2
        && children.allSatisfy { outgoing[$0.id] == nil && incoming[$0.id]?.count == 1 }
      let item = place(node, parent: parent, x: x, maxWidth: room, tint: tint, fullWidth: pair)
      placed.append(item)
      cursor += item.height + 14
      if pair {
        let half = (room - 12) / 2
        let columns = children.enumerated().map { i, child in
          seen.insert(child.id)
          return place(child, parent: node.id, x: x + Double(i) * (half + 12),
            maxWidth: half, tint: tint, fullWidth: true, column: true)
        }
        placed += columns
        cursor += (columns.map(\.height).max() ?? 0) + 14
      } else {
        for child in children { visit(child, parent: node.id, depth: depth + 1, tint: tint) }
      }
    }
    for (i, root) in roots.enumerated() {
      visit(root, parent: nil, depth: 0, tint: colors[i % colors.count])
      cursor += 18
    }
    // 共享节点只放一次，其他可见父节点以文字标明，避免连线穿过正文。
    for i in placed.indices {
      let p = placed[i]
      placed[i].relations = (incoming[p.id] ?? []).compactMap { edge -> String? in
        guard seen.contains(edge.from), !collapsed.contains(edge.from) else { return nil }
        if edge.from == p.parent { return edge.relation }
        return (nodes[edge.from]?.title ?? "") + " · " + edge.relation
      }.joined(separator: "  /  ")
    }
    return Self(items: placed, width: width, height: cursor)
  }

  func svg(_ document: VTDocument) -> String {
    func escape(_ text: String) -> String {
      text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
    var body = "<rect width='100%' height='100%' fill='white'/>"
    for p in items {
      guard let parent = items.first(where: { $0.id == p.parent }) else { continue }
      if p.column {
        body += "<path d='M \(p.x + 18) \(parent.y + parent.height) V \(p.y)' stroke='\(p.hex)' stroke-opacity='.55'/>"
        continue
      }
      let x = p.x - 18, y = p.y + p.height / 2
      body += "<path d='M \(x) \(parent.y + parent.height) V \(y - 8) q 0 8 8 8 H \(p.x)' fill='none' stroke='\(p.hex)' stroke-opacity='.55'/>"
    }
    for p in items {
      guard let node = document.analysis.graph.nodes.first(where: { $0.id == p.id }) else { continue }
      let topic = node.kind == .topic
      body += "<g><title>\(escape(node.detail))</title><rect x='\(p.x)' y='\(p.y)' width='\(p.width)' height='\(p.height)' rx='\(topic ? 20 : 15)' fill='\(p.hex)' fill-opacity='.07'/>"
      var bold = node.title.count
      for (i, line) in p.lines.enumerated() {
        let first = String(line.prefix(bold))
        bold -= first.count
        let rest = String(line.dropFirst(first.count))
        let y = p.y + (topic ? 25 : 28) + Double(i * 23)
        body += "<text x='\(p.x + 16)' y='\(y)' font-size='15' fill='\(topic ? p.hex : "#20242B")'><tspan font-weight='600'>\(escape(first))</tspan>\(escape(rest))</text>"
      }
      if !topic {
        let caption = escape(p.caption(node, document))
        body += "<text x='\(p.x + 16)' y='\(p.y + p.height - 13)' fill='\(p.hex)' font-size='11'>\(caption)</text>"
      }
      body += "</g>"
    }
    return "<svg xmlns='http://www.w3.org/2000/svg' width='\(Int(width))' height='\(Int(height))' viewBox='0 0 \(width) \(height)' font-family='PingFang SC, sans-serif'>" + body + "</svg>"
  }
}
