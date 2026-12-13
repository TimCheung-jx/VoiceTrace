import AppKit
import PDFKit

@main struct ExportChecks {
  @MainActor static func main() throws {
    let base = URL(fileURLWithPath: CommandLine.arguments[1])
    let folder = base.appendingPathComponent("outputs/VoiceTrace-0.13-pages")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var doc = VTFixture.source()
    let raw = try String(contentsOf: base.appendingPathComponent("Next/Fixtures/response.json"), encoding: .utf8)
    doc.analysis = try VTAnalyzer.ingest(raw, document: doc, model: "fictional")
    let pages = [("总览", "总览", "原文"), ("原文", "原文", "林悦"), ("观点图", "观点图", "议题"), ("会议纪要", "会议纪要", "电脑端"), ("行动", "待办清单", "周五")]
    for (page, label, expected) in pages {
      let text = doc.pageText(page)
      precondition(text.contains(expected))
      let pdf = page == "会议纪要" ? VTExporter.minutesPDF(doc) : VTExporter.pdf(title: doc.title + "-" + label, text: text)
      guard let document = PDFDocument(data: pdf), let read = document.string else { preconditionFailure("PDF无法重开读取") }
      precondition(read.contains(expected) && !read.contains("## "))
      if page == "会议纪要" {
        precondition(read.contains("试点范围与分歧") && read.contains("验收指标"))
      }
      let word = try VTExporter.word(title: doc.title + "-" + label, text: text)
      let reopened = try NSAttributedString(data: word, options: [.documentType: NSAttributedString.DocumentType.officeOpenXML], documentAttributes: nil)
      precondition(reopened.string.contains(expected) && !reopened.string.contains("## "))
      try pdf.write(to: folder.appendingPathComponent(label + ".pdf"))
      try word.write(to: folder.appendingPathComponent(label + ".docx"))
      try text.write(to: folder.appendingPathComponent(label + ".md"), atomically: true, encoding: .utf8)
      let share = try VTExporter.shareFile(doc, title: label, text: text, graph: page == "观点图")
      let bytes = try Data(contentsOf: share)
      if page == "观点图" { precondition(share.pathExtension == "png" && NSBitmapImageRep(data: bytes) != nil) }
      else { precondition(share.pathExtension == "pdf" && PDFDocument(data: bytes)?.string?.contains(expected) == true) }
    }
    var covers = Set<Data>()
    for palette in VTMinutesPalette.allCases {
      let pdf = PDFDocument(data: VTExporter.minutesPDF(doc, palette: palette))!
      let cover = pdf.page(at: 0)!.thumbnail(of: NSSize(width: 200, height: 280), for: .mediaBox)
      precondition(covers.insert(cover.tiffRepresentation!).inserted && pdf.string!.contains("验收指标"))
    }
    var long = doc
    long.analysis.minutes = (1...30).map { i in
      VTMinute(id: "m\(i)", category: "讨论", title: "议题要点\(i)",
        detail: String(repeating: "提交试点记录，确认验收结果。", count: 6) + "末尾标记\(i)完",
        sourceIDs: ["u1"])
    }
    let longPDF = PDFDocument(data: VTExporter.minutesPDF(long))!
    let content = longPDF.string!.filter { !$0.isWhitespace }
    precondition(longPDF.pageCount > 1 && (1...30).allSatisfy { content.contains("末尾标记\($0)完") })
    precondition(VTExporter.filename("A/B:会议-原文", ext: "pdf") == "A-B-会议-原文.pdf")
    print("PASS: 五个页面的Word/PDF重开读取及内容对应；标题排版；分享文件本地生成（观点图PNG，其余PDF）；下载文件名。未打开分享面板或发送文件。")
  }
}
