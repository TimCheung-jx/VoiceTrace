import SwiftUI

struct VTGraphView: View {
  @ObservedObject var w: VTWorkspace
  @State private var zoom: Double = 1
  @State private var collapsed = Set<String>()
  var graph: VTGraph {
    let full = w.document.analysis.graph
    var keep = Set(full.nodes.map { $0.id })
    if w.onlyDisputes {
      keep = Set(w.document.analysis.disputes.flatMap { $0.positionIDs })
      for _ in 0..<full.nodes.count {
        let old = keep
        for edge in full.edges where keep.contains(edge.to) { keep.insert(edge.from) }
        if old == keep { break }
      }
    }
    if let speaker = w.filterSpeaker {
      var selected = Set(full.nodes.filter { $0.speakerID == speaker }.map { $0.id })
      for _ in 0..<full.nodes.count {
        let old = selected
        for edge in full.edges where selected.contains(edge.to) { selected.insert(edge.from) }
        if old == selected { break }
      }
      keep.formIntersection(selected)
    }
    return VTGraph(
      nodes: full.nodes.filter { keep.contains($0.id) },
      edges: full.edges.filter { keep.contains($0.from) && keep.contains($0.to) })
  }
  private var modePicker: some View {
    Picker("视图", selection: $w.onlyDisputes) {
      Text("完整观点图").tag(false)
      Text("分歧视图").tag(true)
    }.pickerStyle(.segmented).frame(width: 220)
  }
  private var speakerPicker: some View {
    Picker("发言人", selection: $w.filterSpeaker) {
      Text("所有发言人").tag(nil as String?)
      ForEach(w.document.speakers) { s in Text(s.name).tag(Optional(s.id)) }
    }.labelsHidden().frame(width: 135)
  }
  private func zoomControls() -> some View {
    Group {
      Button {
        zoom = max(0.3, zoom - 0.1)
      } label: {
        Image(systemName: "minus.magnifyingglass")
      }.help("缩小")
      Text("\(Int(zoom*100))%").monospacedDigit().font(.caption).frame(width: 38)
      Button {
        zoom = min(1.6, zoom + 0.1)
      } label: {
        Image(systemName: "plus.magnifyingglass")
      }.help("放大")
      Button("适应窗口") {
        zoom = 1
      }
      Menu {
        Button("展开全部") { collapsed = [] }
        Button("收起议题") { collapsed = Set(graph.nodes.filter { $0.kind == .topic }.map { $0.id }) }
      } label: {
        Image(systemName: "ellipsis")
      }.menuStyle(.borderlessButton).fixedSize()
    }
  }
  var body: some View {
    GeometryReader { geo in
      VStack(spacing: 0) {
        Group {
          if geo.size.width < 720 {
            VStack(spacing: 10) {
              HStack {
                modePicker
                Spacer()
                speakerPicker
              }
              HStack {
                zoomControls()
                Spacer()
              }
            }
          } else {
            HStack(spacing: 12) {
              modePicker
              speakerPicker
              Spacer(minLength: 4)
              zoomControls()
            }
          }
        }.buttonStyle(.borderless).padding(.horizontal, 18).padding(.vertical, 12).background(
          .background)
        Divider()
        if graph.nodes.isEmpty {
          VTEmpty(
            title: w.onlyDisputes ? "没有可展示的分歧" : "观点图尚未生成",
            detail: w.onlyDisputes ? "没有明确分歧时不会人为制造对立。也可切换完整观点图查看讨论。" : "整理成功后将在此显示议题、观点和关系。",
            symbol: "point.3.connected.trianglepath.dotted")
        } else {
          GeometryReader { canvas in
            let layout = VTLayout.make(graph, collapsed: collapsed, width: min(850, geo.size.width - 18))
            ScrollView([.horizontal, .vertical]) {
              VTBranchMap(layout: layout, document: w.document, selected: w.selectedNode,
                collapsed: collapsed, select: { w.select($0) }, toggle: { id in
                  if !collapsed.insert(id).inserted { collapsed.remove(id) }
                })
                .scaleEffect(zoom, anchor: .topLeading)
                .frame(width: layout.width * zoom, height: layout.height * zoom, alignment: .topLeading)
                .frame(minWidth: canvas.size.width - 18, minHeight: canvas.size.height, alignment: .top)
            }.background(Color.white)
          }
        }
        if w.onlyDisputes && !w.document.analysis.disputes.isEmpty {
          Divider()
          ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
              ForEach(w.document.analysis.disputes) { d in
                Button {
                  w.reveal(d.sourceIDs)
                } label: {
                  VStack(alignment: .leading, spacing: 5) {
                    Text(d.title).font(.callout.bold())
                    Text(d.category + " · " + d.outcome).font(.caption).lineLimit(2)
                  }.frame(width: 300, alignment: .leading).padding(12).background(VTStyle.soft)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }.buttonStyle(.plain)
              }
            }.padding(12)
          }.frame(height: 100)
        }
      }
    }
  }
}
