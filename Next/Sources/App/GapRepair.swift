import Foundation
import class Network.NWPathMonitor

final class VTNetworkRecovery {
  private let monitor = NWPathMonitor()
  init(_ changed: @escaping @MainActor (Bool) -> Void) {
    monitor.pathUpdateHandler = { path in
      let available = path.status == .satisfied
      Task { @MainActor in changed(available) }
    }
    monitor.start(queue: .main)
  }
  deinit { monitor.cancel() }
}

extension VTDocument {
  mutating func queueGaps(_ intervals: [Range<Double>], audio file: VTAudio, service: String) {
    var spans: [Range<Double>] = []
    for span in intervals.sorted(by: { $0.lowerBound < $1.lowerBound }) {
      let start = max(file.offset, span.lowerBound)
      let end = min(file.offset + file.duration, span.upperBound)
      guard end > start else { continue }
      if let last = spans.last, last.upperBound >= start {
        spans[spans.count - 1] = last.lowerBound..<max(end, last.upperBound)
      } else {
        spans.append(start..<end)
      }
    }
    var jobs = pendingGaps ?? []
    for span in spans {
      var start = span.lowerBound
      while start < span.upperBound {
        let end = min(start + 300, span.upperBound)
        if end - start >= 1.0 / 16000 {
          jobs.append(VTGap(audioID: file.id, start: start, end: end, service: service))
        }
        start = end
      }
    }
    pendingGaps = jobs.isEmpty ? nil : jobs
  }

  mutating func consumeGaps(audioID: String, span: Range<Double>, rows: [Sentence]) {
    guard let jobs = pendingGaps else { return }
    var remaining: [VTGap] = []
    for gap in jobs {
      let start = max(span.lowerBound, gap.start)
      let end = min(span.upperBound, gap.end)
      guard gap.audioID == audioID, start < end,
            rows.contains(where: { $0.start < end && $0.end > start }) else {
        remaining.append(gap)
        continue
      }
      if gap.start < start {
        remaining.append(VTGap(audioID: audioID, start: gap.start, end: start, service: gap.service, retry: gap.retry))
      }
      if end < gap.end {
        remaining.append(VTGap(audioID: audioID, start: end, end: gap.end, service: gap.service, retry: gap.retry))
      }
    }
    pendingGaps = remaining.isEmpty ? nil : remaining
  }

  mutating func mergeSpeech(_ rows: [Sentence], track: String) {
    let before = utterances
    for row in rows {
      let id = vtID("\(track)|\(row.start)|\(row.end)|\(row.text)")
      let overlaps = before.indices.filter { index in
        let old = before[index]
        return old.start == row.start || (old.start < row.end && old.end > row.start)
      }
      if !overlaps.isEmpty {
        if let match = overlaps.first(where: { before[$0].text == row.text }) {
          if utterances[match].speakerID == nil && !row.speaker.contains("区分") {
            let voice = registerVoice(track: track + "|" + row.speaker)
            utterances[match].speakerID = voice
          }
        } else if unfinished?.contains(where: { $0.id == id }) != true {
          let label = "补转写待核对 " + vtTime(row.start) + " · " + row.text
          unfinished = (unfinished ?? []) + [VTDraft(id: id, text: label)]
        }
        continue
      }
      guard !utterances.contains(where: { $0.id == id }) else { continue }
      let voice = row.speaker.contains("区分") ? nil : registerVoice(track: track + "|" + row.speaker)
      utterances.append(VTUtterance(id: id, start: row.start, end: row.end, speakerID: voice, text: row.text))
    }
    utterances.sort { $0.start < $1.start }
    if utterances != before { invalidate() }
  }
}

extension VTWorkspace {
  var gapService: String {
    let profile = settings.activeSpeech
    return vtID(profile.keyAccount + "|" + profile.fileModel)
  }

  func checkedClip(_ audio: VTAudio, meeting: String, start: Double, end: Double) throws -> Recording {
    let folder = root.resolvingSymlinksInPath().appendingPathComponent("audio").appendingPathComponent(meeting)
    let file = URL(fileURLWithPath: audio.path).resolvingSymlinksInPath()
    guard !meeting.isEmpty, !meeting.contains("/"), meeting != ".", meeting != "..",
          file.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path,
          file.pathExtension.lowercased() == "wav", start >= audio.offset, end > start,
          end <= audio.offset + audio.duration, end - start <= 300.000001,
          (try file.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else {
      throw AppError("录音不在本场会议目录内或片段范围异常，请检查原始录音")
    }
    return Recording(path: file.path, offset: start, duration: end - start)
  }

  func networkChanged(_ available: Bool) {
    defer { networkAvailable = available }
    guard networkAvailable == false, available else { return }
    recorder.networkRestored()
    resumeRepairs(networkReturned: true)
  }

  func resumeRepairs(retryCurrent: Bool = false, networkReturned: Bool = false) {
    guard saved, let repository,
          ProcessInfo.processInfo.environment["VTNEXT_QA"] != "1" || gapRequest != nil else { return }
    if retryCurrent || networkReturned {
      for item in documents where !item.trashed {
        var doc = item.id == document.id ? document : item
        guard var jobs = doc.pendingGaps else { continue }
        for i in jobs.indices where jobs[i].service == gapService {
          if (retryCurrent && doc.id == document.id) || (networkReturned && jobs[i].retry == .network) {
            jobs[i].retry = nil
          }
        }
        if jobs != doc.pendingGaps {
          doc.pendingGaps = jobs
          do { try storeRepair(doc, in: repository) }
          catch { issue = "补转写任务未保存，请检查磁盘空间"; return }
        }
      }
    }
    guard repairWorker == nil else { return }
    repairWorker = Task {
      defer { self.repairWorker = nil; self.repairingID = nil }
      var attempted = Set<String>()
      while !Task.isCancelled {
        let available = self.documents.reversed().filter {
          !$0.trashed && $0.id != self.manualRepairID && $0.capture != "正在收尾"
        }
        guard let (meeting, gap) = available.lazy.compactMap({ doc -> (String, VTGap)? in
          guard let next = doc.pendingGaps?.first(where: {
            $0.retry == nil && !attempted.contains($0.id) && $0.service == self.gapService
          }) else { return nil }
          return (doc.id, next)
        }).first else { return }
        attempted.insert(gap.id)
        self.repairingID = meeting
        defer {
          if self.document.id == meeting { self.repairProgressed() }
        }
        do {
          let profile = self.settings.activeSpeech
          let key = await self.credentialReader(profile.keyAccount)
          guard !key.isEmpty else { throw AppError("请检查语音服务凭据") }
          let cloud = Cloud(config: self.settings.services)
          let rows: [Sentence] = try await self.retryGap {
            guard let doc = try repository.load(meeting), !doc.trashed,
                  doc.pendingGaps?.contains(gap) == true, self.gapService == gap.service,
                  let audio = doc.audio.first(where: { $0.id == gap.audioID }) else {
              throw AppError("该片段已暂停处理")
            }
            let clip = try self.checkedClip(audio, meeting: meeting, start: gap.start, end: gap.end)
            if let mock = self.gapRequest { return try await mock(clip, audio.offset) }
            return try await cloud.diarize(clip, key: key, sliceFrom: audio.offset)
          }
          try Task.checkCancellation()
          let valid = rows.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
              $0.start >= gap.start && $0.end >= $0.start && $0.end <= gap.end + 0.5
          }
          guard !valid.isEmpty else { throw AppError("片段未返回有效文字") }
          let current = self.document.id == meeting
          guard self.saved, var doc = current ? self.document : try repository.load(meeting),
                !doc.trashed, doc.pendingGaps?.contains(gap) == true else { continue }
          doc.mergeSpeech(valid, track: gap.id)
          doc.pendingGaps?.removeAll { $0.id == gap.id }
          if doc.pendingGaps?.isEmpty == true { doc.pendingGaps = nil }
          try self.storeRepair(doc, in: repository)
          if current && !self.recording { self.status = "已补入断线片段，重叠内容可在未定稿核对" }
        } catch {
          guard !Task.isCancelled else { return }
          if self.saved, var doc = self.documents.first(where: { $0.id == meeting && !$0.trashed }) {
            if self.document.id == meeting { doc = self.document }
            if let i = doc.pendingGaps?.firstIndex(of: gap) {
              doc.pendingGaps?[i].retry = Self.isTransient(error) ? .network : .manual
              do { try self.storeRepair(doc, in: repository) }
              catch { self.issue = "补转写状态未保存，请检查磁盘空间"; return }
            }
          }
          if self.document.id == meeting && !self.recording {
            self.status = "断线片段尚未补齐，已保留录音和任务，可在原文页重试"
          }
        }
      }
    }
  }

  private func storeRepair(_ doc: VTDocument, in repository: VTRepository) throws {
    try repository.save(doc)
    if document.id == doc.id { document = doc }
    if let i = documents.firstIndex(where: { $0.id == doc.id }) { documents[i] = doc }
  }

  private func retryGap(_ operation: () async throws -> [Sentence]) async throws -> [Sentence] {
    for delay in [UInt64(2), 8, 30] {
      do { return try await operation() }
      catch {
        guard Self.isTransient(error) else { throw error }
        try await Task.sleep(nanoseconds: delay * 1_000_000_000)
      }
    }
    return try await operation()
  }
}
