import Foundation

extension VTDocument {
  var transcriptText: String {
    utterances.map { "[" + timeLabel($0) + "] " + speaker($0.speakerID) + "：" + $0.text }.joined(
      separator: "\n\n")
  }
  var overviewText: String {
    let summary =
      "录音时长：" + vtTime(audio.reduce(0) { $0 + $1.duration })
      + "\n原文：\(utterances.count)段；已区分声音：\(speakers.count)位"
    let highlights = analysis.minutes.prefix(3).map {
      "## " + $0.category + " · " + $0.title + "\n" + $0.detail
    }.joined(separator: "\n\n")
    return summary + (highlights.isEmpty ? "\n\n尚未生成会议摘要。" : "\n\n" + highlights)
      + "\n\n待办：\(analysis.tasks.count)项；分歧：\(analysis.disputes.count)项；章节：\(analysis.chapters.count)项"
  }
  func pageText(_ page: String, disputes: Bool = false) -> String {
    switch page {
    case "总览": return overviewText
    case "原文": return transcriptText
    case "观点图": return plain(disputes ? .disputes : .graph)
    case "会议纪要": return plain(.minutes)
    case "行动": return plain(.tasks)
    case "笔记": return notes
    default: return ""
    }
  }
}

// 仅按共用原文关联章节与纪要。跨章节要点只展示一次，不猜测无引用的归属。
struct VTMinutesReport {
  struct Topic {
    let title: String
    let summary: String
    let ids: [String]
    let range: String
    var rows: [VTMinute]
  }
  let title: String
  let date: String
  let intro: String
  let tags: [String]
  let duration: String?
  let topics: [Topic]
  let labels: [String: String]

  init(_ doc: VTDocument) {
    title = doc.title
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy年M月d日  HH:mm"
    date = formatter.string(from: doc.created)
    let analysis = doc.analysis
    intro = (analysis.minutes.first { $0.category == "背景" } ?? analysis.minutes.first)?.detail ?? ""
    var keywords: [String] = []
    for node in analysis.graph.nodes where node.kind == .topic && node.title.count <= 12 {
      if !keywords.contains(node.title) { keywords.append(node.title) }
      if keywords.count == 3 { break }
    }
    tags = keywords
    let seconds = doc.audio.reduce(0) { $0 + $1.duration }
    let sequence = doc.timing == "sequence"
    if seconds > 0 { duration = "录音时长  " + vtTime(seconds) }
    else if !sequence, let end = doc.utterances.map(\.end).max(), end > 0 {
      duration = "原文截至  " + vtTime(end)
    } else { duration = nil }
    var index: [String: Int] = [:]
    var times: [String: String] = [:]
    for (i, row) in doc.utterances.enumerated() {
      index[row.id] = i
      times[row.id] = sequence ? "第\(i + 1)段" : vtTime(row.start)
    }
    labels = times
    func topic(_ name: String, _ summary: String, _ ids: [String], _ rows: [VTMinute]) -> Topic {
      let positions = Set(ids.compactMap { index[$0] }).sorted()
      let ordered = positions.map { doc.utterances[$0].id }
      var range = ""
      if let first = ordered.first, let last = ordered.last {
        let start = times[first] ?? ""
        let end = sequence ? times[last] ?? "" : vtTime(positions.map { doc.utterances[$0].end }.max() ?? 0)
        range = start == end ? start : start + " – " + end
      }
      return Topic(title: name, summary: summary, ids: ordered, range: range, rows: rows)
    }
    func start(_ topic: Topic) -> Int { topic.ids.first.flatMap { index[$0] } ?? .max }
    var groups = analysis.chapters.map { topic($0.title, $0.detail, $0.sourceIDs, []) }
      .sorted { start($0) < start($1) }
    let references = groups.map { Set($0.ids) }
    for var row in analysis.minutes {
      row.sourceIDs = row.sourceIDs.sorted { (index[$0] ?? .max) < (index[$1] ?? .max) }
      let hits = references.map { $0.intersection(row.sourceIDs).count }
      if let best = hits.max(), best > 0, let i = hits.firstIndex(of: best) {
        groups[i].rows.append(row)
      } else {
        groups.append(topic(row.title, "", row.sourceIDs, [row]))
      }
    }
    topics = groups.sorted { start($0) < start($1) }
  }
}
