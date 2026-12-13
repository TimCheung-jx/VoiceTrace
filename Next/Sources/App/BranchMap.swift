import SwiftUI

private extension VTPlacement {
  var color: Color {
    Color(red: Double(tint >> 16) / 255, green: Double((tint >> 8) & 255) / 255,
      blue: Double(tint & 255) / 255)
  }
}

// 屏幕和图片使用同一布局。导出时不渲染按钮、选中框或折叠控件。
struct VTBranchMap: View {
  let layout: VTLayout
  let document: VTDocument
  var selected: String?
  var collapsed = Set<String>()
  var select: ((VTNode) -> Void)?
  var toggle: ((String) -> Void)?

  var body: some View {
    ZStack(alignment: .topLeading) {
      ForEach(layout.items) { p in
        if let parent = layout.items.first(where: { $0.id == p.parent }) {
          Path { path in
            if p.column {
              path.move(to: CGPoint(x: p.x + 18, y: parent.y + parent.height))
              path.addLine(to: CGPoint(x: p.x + 18, y: p.y))
              return
            }
            let x = p.x - 18, y = p.y + p.height / 2
            path.move(to: CGPoint(x: x, y: parent.y + parent.height))
            path.addLine(to: CGPoint(x: x, y: y - 8))
            path.addQuadCurve(to: CGPoint(x: x + 8, y: y), control: CGPoint(x: x, y: y))
            path.addLine(to: CGPoint(x: p.x, y: y))
          }.stroke(p.color.opacity(0.52), lineWidth: 1).allowsHitTesting(false)
        }
      }
      ForEach(layout.items) { p in
        if let node = document.analysis.graph.nodes.first(where: { $0.id == p.id }) {
          item(node, p).position(x: p.x + p.width / 2, y: p.y + p.height / 2)
        }
      }
    }.frame(width: layout.width, height: layout.height, alignment: .topLeading)
      .background(Color.white).environment(\.colorScheme, .light)
  }

  @ViewBuilder private func item(_ node: VTNode, _ p: VTPlacement) -> some View {
    let topic = node.kind == .topic
    let shape = RoundedRectangle(cornerRadius: topic ? 20 : 15)
    let label = VStack(alignment: .leading, spacing: 5) {
      Text(content(node, p)).font(.system(size: 15)).lineSpacing(5)
        .foregroundStyle(topic ? p.color : Color(white: 0.12)).fixedSize()
      if !topic {
        Text(p.caption(node, document)).font(.system(size: 11)).foregroundStyle(p.color)
          .lineLimit(1).truncationMode(.middle)
      }
    }.padding(.horizontal, 16).frame(width: p.width, height: p.height, alignment: .leading)
      .background(p.color.opacity(0.07), in: shape)
      .overlay(shape.stroke(p.color, lineWidth: selected == p.id ? 1.5 : 0))
      .contentShape(shape)
    if let select, let toggle {
      let hasChildren = document.analysis.graph.edges.contains { $0.from == p.id }
      let folded = collapsed.contains(p.id)
      Button { select(node) } label: { label }.buttonStyle(.plain)
        .help(node.detail).accessibilityLabel(node.kind.label + "，" + node.title + "，查看原文")
        .overlay(alignment: .trailing) {
          if hasChildren && (topic || folded) {
            Button { toggle(p.id) } label: {
              Image(systemName: folded ? "chevron.right" : "chevron.down")
                .font(.system(size: 10, weight: .semibold)).foregroundStyle(p.color)
                .frame(width: 28, height: 28).contentShape(Rectangle())
            }.buttonStyle(.plain).help(folded ? "展开分支" : "收起分支")
          }
        }.contextMenu {
          if hasChildren { Button(folded ? "展开分支" : "收起分支") { toggle(p.id) } }
          Button("查看原文") { select(node) }
        }
    } else { label }
  }
  private func content(_ node: VTNode, _ p: VTPlacement) -> AttributedString {
    var result = AttributedString(p.lines.joined(separator: "\n"))
    var count = 0
    var end = result.startIndex
    while end < result.endIndex && count < node.title.count {
      if result.characters[end] != "\n" { count += 1 }
      end = result.characters.index(after: end)
    }
    result[result.startIndex..<end].font = .system(size: 15, weight: .semibold)
    return result
  }
}
