import SwiftUI

enum VTMinutesPalette: String, CaseIterable {
  case violet, ocean, jade, amber, rose, graphite

  static let preferenceKey = "minutesPalette"
  static var current: Self {
    UserDefaults.standard.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? .violet
  }

  private var colors: (name: String, accent: UInt32, paper: UInt32, wash: UInt32, cover: UInt32) {
    switch self {
    case .violet: return ("雾紫", 0x6E4AAB, 0xF7F6FA, 0xE3DEEF, 0xB3A1D4)
    case .ocean: return ("海蓝", 0x235C91, 0xF3F8FD, 0xDCEAF6, 0x8CBBE0)
    case .jade: return ("青竹", 0x246952, 0xF3F8F5, 0xDEEDE4, 0x94C7B1)
    case .amber: return ("琥珀", 0x854F17, 0xFBF7F0, 0xF5E7D0, 0xDEB780)
    case .rose: return ("玫瑰", 0x913C60, 0xFBF4F6, 0xF3DEE6, 0xDCADC0)
    case .graphite: return ("石墨", 0x425366, 0xF5F6F7, 0xE1E5EA, 0xADB8C7)
    }
  }
  private func color(_ rgb: UInt32) -> Color {
    Color(red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
  }
  var name: String { colors.name }
  var accent: Color { color(colors.accent) }
  var paper: Color { color(colors.paper) }
  var cover: LinearGradient {
    LinearGradient(colors: [paper, color(colors.wash), color(colors.cover)],
      startPoint: .bottomLeading, endPoint: .topTrailing)
  }
}

struct VTMinutesPalettePicker: View {
  @Binding var selection: VTMinutesPalette
  @State private var open = false
  var body: some View {
    Button { open.toggle() } label: {
      Label("配色 · " + selection.name, systemImage: "paintpalette")
    }.buttonStyle(.borderless).help("选择会议纪要配色")
      .popover(isPresented: $open) {
        VStack(alignment: .leading, spacing: 14) {
          Text("纪要配色").font(.headline)
          LazyVGrid(columns: Array(repeating: GridItem(.fixed(82)), count: 3), spacing: 12) {
            ForEach(VTMinutesPalette.allCases, id: \.self) { palette in
              Button {
                selection = palette
                open = false
              } label: {
                VStack(spacing: 6) {
                  RoundedRectangle(cornerRadius: 7).fill(palette.cover).frame(height: 38)
                    .overlay(alignment: .leading) {
                      Image(systemName: palette == selection ? "checkmark.circle.fill" : "text.alignleft")
                        .foregroundStyle(palette.accent).padding(8)
                    }
                  Text(palette.name).font(.callout)
                }.contentShape(Rectangle())
              }.buttonStyle(.plain).accessibilityLabel(palette.name)
                .accessibilityAddTraits(palette == selection ? .isSelected : [])
            }
          }
        }.padding(16)
      }
  }
}

struct VTMinutesView: View {
  let report: VTMinutesReport
  var palette: VTMinutesPalette = .violet
  var proxy: ScrollViewProxy?
  var reveal: (([String]) -> Void)?
  @State private var folded = Set<Int>()
  private let ink = Color(red: 0.12, green: 0.13, blue: 0.16)

  var body: some View {
    VStack(spacing: 0) {
      cover
      stats
      VStack(spacing: 0) {
        ForEach(report.topics.indices, id: \.self) { i in
          Button {
            folded.remove(i)
            DispatchQueue.main.async { proxy?.scrollTo(i, anchor: .top) }
          } label: { entry(i) }.buttonStyle(.plain)
        }
      }.padding(.bottom, 18).background(Color.white)
      ForEach(report.topics.indices, id: \.self) { i in
        let topic = report.topics[i]
        VStack(spacing: 0) {
          Button {
            if !folded.insert(i).inserted { folded.remove(i) }
          } label: { heading(i) }.buttonStyle(.plain)
          if !folded.contains(i) {
            if !topic.summary.isEmpty { summary(topic) }
            ForEach(topic.rows.indices, id: \.self) { j in
              point(topic, j)
            }
          }
        }.padding(.bottom, 22).id(i)
        Divider()
      }
    }.background(palette.paper).foregroundStyle(ink).environment(\.colorScheme, .light)
  }

  var cover: some View {
    VStack(alignment: .leading, spacing: 13) {
      HStack(spacing: 8) {
        Capsule().fill(palette.accent).frame(width: 19, height: 2)
        Text("会议纪要").font(.system(size: 13, weight: .semibold)).tracking(2).foregroundStyle(palette.accent)
      }
      Text(report.title).font(.custom("Songti SC Bold", size: 33)).fixedSize(horizontal: false, vertical: true)
      Label(report.date, systemImage: "clock").font(.system(size: 13)).foregroundStyle(ink.opacity(0.7))
      if !report.intro.isEmpty {
        Text(report.intro).lineSpacing(5).font(.system(size: 14)).lineLimit(3).foregroundStyle(ink.opacity(0.8))
      }
      if !report.tags.isEmpty {
        HStack(spacing: 8) {
          ForEach(report.tags, id: \.self) { tag in
            Text(tag).font(.system(size: 12)).padding(.horizontal, 12).padding(.vertical, 6)
              .overlay(Capsule().stroke(palette.accent.opacity(0.22)))
          }
        }.padding(.top, 3)
      }
    }.frame(maxWidth: .infinity, alignment: .leading).padding(32)
      .background {
        GeometryReader { g in
          let center = CGPoint(x: g.size.width * 0.8, y: g.size.height * 0.32)
          palette.cover
          Path { path in
            for radius in stride(from: 86.0, through: 480.0, by: 57.0) {
              path.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius,
                width: radius * 2, height: radius * 2))
            }
          }.stroke(.white.opacity(0.38), lineWidth: 0.8)
        }.clipped()
      }.foregroundStyle(ink)
  }
  var stats: some View {
    HStack(spacing: 24) {
      Text("议题  \(report.topics.count)").fontWeight(.semibold).foregroundStyle(palette.accent)
      if let duration = report.duration { Text(duration).monospacedDigit() }
      Spacer()
    }.font(.system(size: 14)).foregroundStyle(ink).padding(.horizontal, 32).padding(.vertical, 19)
      .background(Color.white).overlay(alignment: .bottom) { Divider() }
  }
  func entry(_ i: Int) -> some View {
    let topic = report.topics[i]
    return HStack(spacing: 16) {
      Circle().fill(palette.accent).frame(width: 7, height: 7).padding(3)
        .background(palette.accent.opacity(0.13), in: Circle())
      VStack(alignment: .leading, spacing: 4) {
        Text(topic.title).font(.system(size: 16, weight: .semibold)).foregroundStyle(palette.accent)
        if !topic.range.isEmpty {
          Text(topic.range).font(.system(size: 13)).monospacedDigit().foregroundStyle(ink.opacity(0.65))
        }
      }
      Spacer()
      if reveal != nil { Image(systemName: "chevron.right").foregroundStyle(ink.opacity(0.4)) }
    }.padding(.vertical, 12).background(alignment: .leading) {
      Rectangle().fill(palette.accent.opacity(0.22)).frame(width: 1).padding(.leading, 6)
        .padding(.top, i == 0 ? 32 : 0).padding(.bottom, i + 1 == report.topics.count ? 32 : 0)
    }.padding(.horizontal, 32).contentShape(Rectangle()).background(Color.white)
  }
  func heading(_ i: Int) -> some View {
    let topic = report.topics[i]
    return VStack(alignment: .leading, spacing: 10) {
      HStack {
        if !topic.range.isEmpty { Label(topic.range, systemImage: "clock").monospacedDigit() }
        else { Text("议题 \(i + 1)") }
        Spacer()
        if reveal != nil { Image(systemName: folded.contains(i) ? "chevron.right" : "chevron.down") }
      }.font(.system(size: 14, weight: .semibold)).foregroundStyle(palette.accent)
      Text(topic.title).font(.custom("Songti SC Bold", size: 23)).foregroundStyle(ink)
      Capsule().fill(palette.accent).frame(width: 36, height: 3)
    }.padding(.horizontal, 32).padding(.top, 27).padding(.bottom, 16).contentShape(Rectangle())
  }
  func summary(_ topic: VTMinutesReport.Topic) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 12) {
      Text(topic.summary).textSelection(.enabled)
      Spacer(minLength: 0)
      citation(topic.ids)
    }.font(.system(size: 14)).lineSpacing(6).foregroundStyle(ink).padding(16)
      .background(palette.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 13)).padding(.horizontal, 32)
  }
  func point(_ topic: VTMinutesReport.Topic, _ j: Int) -> some View {
    let row = topic.rows[j]
    return VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .firstTextBaseline, spacing: 10) {
        Text("\(j + 1)").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
          .frame(width: 22, height: 22).background(palette.accent, in: RoundedRectangle(cornerRadius: 6))
        Text(topic.summary.isEmpty ? row.category : row.title).font(.system(size: 16, weight: .semibold))
        Spacer()
        citation(row.sourceIDs)
      }
      HStack(alignment: .firstTextBaseline, spacing: 12) {
        if !topic.summary.isEmpty { Text(row.category).bold().foregroundStyle(palette.accent).fixedSize() }
        Text(row.detail).lineSpacing(6).textSelection(.enabled)
        Spacer(minLength: 0)
      }.font(.system(size: 14)).padding(17).background(Color.white, in: RoundedRectangle(cornerRadius: 13))
    }.foregroundStyle(ink).padding(.horizontal, 32).padding(.top, 20)
  }
  @ViewBuilder private func citation(_ ids: [String]) -> some View {
    if let label = ids.compactMap({ report.labels[$0] }).first {
      let link = Label(label, systemImage: "text.quote").font(.system(size: 12)).foregroundStyle(palette.accent).fixedSize()
      if let reveal {
        Button { reveal(ids) } label: { link }.buttonStyle(.plain).help("查看引用原文")
      } else { link }
    }
  }
}

extension VTExporter {
  static func minutesPDF(_ doc: VTDocument, palette: VTMinutesPalette = .current) -> Data {
    let report = VTMinutesReport(doc)
    let view = VTMinutesView(report: report, palette: palette)
    let data = NSMutableData()
    var box = CGRect(x: 0, y: 0, width: 595, height: 842)
    guard let consumer = CGDataConsumer(data: data as CFMutableData),
      let context = CGContext(consumer: consumer, mediaBox: &box, nil)
    else { return Data() }
    let page = box.insetBy(dx: 30, dy: 34)
    let contentWidth: CGFloat = 810
    let scale = page.width / contentWidth
    var y = page.maxY
    var oversized = false
    func place<V: View>(_ block: V, reserve: CGFloat = 0) {
      let renderer = ImageRenderer(content: block.frame(width: contentWidth).fixedSize(horizontal: false, vertical: true)
        .environment(\.colorScheme, .light))
      renderer.render { size, draw in
        let height = size.height * scale
        if height > page.height { oversized = true; return }
        if y < page.maxY && y - height - reserve < page.minY {
          context.endPDFPage()
          context.beginPDFPage(nil)
          y = page.maxY
        }
        y -= height
        context.saveGState()
        context.translateBy(x: page.minX, y: y)
        context.scaleBy(x: scale, y: scale)
        draw(context)
        context.restoreGState()
      }
    }
    context.beginPDFPage(nil)
    place(view.cover)
    place(view.stats)
    for i in report.topics.indices { place(view.entry(i)) }
    for (i, topic) in report.topics.enumerated() {
      place(view.heading(i).background(palette.paper), reserve: topic.rows.isEmpty ? 60 : 130)
      if !topic.summary.isEmpty { place(view.summary(topic).background(palette.paper)) }
      for j in topic.rows.indices { place(view.point(topic, j).padding(.bottom, 12).background(palette.paper)) }
    }
    context.endPDFPage()
    context.closePDF()
    // 单条内容超过整页时交给 Core Text 按行分页，避免截断原文。
    if oversized { return pdf(title: doc.title, text: doc.plain(.chapters) + "\n" + doc.plain(.minutes), headingColor: NSColor(palette.accent)) }
    return data as Data
  }
}
