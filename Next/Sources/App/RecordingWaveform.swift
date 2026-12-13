import SwiftUI

struct VTRecognitionBar: View {
  @ObservedObject var w: VTWorkspace
  var body: some View {
    TimelineView(.periodic(from: .now, by: 1)) { tick in
      HStack(spacing: 12) {
        Label(w.level < 0.02 ? "输入较弱或静音" : "检测到声音", systemImage: "mic")
        ProgressView(value: Double(w.level)).frame(width: 65)
        Divider().frame(height: 14)
        Circle().fill(w.recognition.phase == .live ? Color.green : Color.orange).frame(
          width: 6, height: 6)
        Text(w.recognition.phase.rawValue).fontWeight(.medium)
        if let last = w.recognition.lastResult {
          Text("最近回字：\(max(0,Int(tick.date.timeIntervalSince(last))))秒前")
        } else {
          Text("尚未返回文字")
        }
        Spacer()
        Button("重新连接识别") { w.recorder.reconnect() }.disabled(
          w.recognition.phase == .connecting || w.recognition.phase == .credentials || w.preparing)
      }.font(.system(size: 11)).foregroundStyle(.secondary)
    }.padding(.horizontal, 24).padding(.vertical, 8).background(Color.white.opacity(0.018))
  }
}

enum VTVoiceActivity {
  case ready, listening, thinking, paused
  var speed: Double {
    switch self {
    case .ready: return 0.38
    case .thinking: return 1.35
    case .listening: return 2.5
    case .paused: return 0
    }
  }
}
struct VTVoiceRing: View {
  let level: Float
  let activity: VTVoiceActivity
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.displayScale) private var displayScale
  private static let spectrum = Gradient(colors: [
    Color(red: 1, green: 0.18, blue: 0.60), Color(red: 0.69, green: 0.19, blue: 1),
    Color(red: 0.21, green: 0.49, blue: 1), Color(red: 0, green: 0.91, blue: 1),
    Color(red: 0.12, green: 1, blue: 0.67), Color(red: 1, green: 0.79, blue: 0.13),
    Color(red: 1, green: 0.32, blue: 0.20), Color(red: 1, green: 0.18, blue: 0.60)
  ])
  private static let samples = (0..<240).map { index in
    let angle = Double(index) * .pi / 120
    return (angle: angle, x: cos(angle), y: sin(angle))
  }
  var body: some View {
    let active = activity != .paused && !reduceMotion
    TimelineView(.animation(minimumInterval: activity == .ready ? 1.0 / 12 : 1.0 / 24, paused: !active)) { tick in
      Canvas { ctx, size in
        let radius = min(size.width, size.height) / 2
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let phase = active ? tick.date.timeIntervalSinceReferenceDate * activity.speed : 0
        let amplitude = activity == .listening && !reduceMotion ? min(1, max(0, Double(level))) : 0
        // 纹路按屏幕像素等距排布：小窗与低倍屏少画几圈，避免糊成一片。
        let rings = max(8, min(34, Int(radius * 0.46 * displayScale / 2.4)))
        let ink = GraphicsContext.Shading.conicGradient(Self.spectrum, center: center)
        let sway = 0.052 + 0.048 * amplitude
        var contours = Array(repeating: Path(), count: rings)
        for (index, sample) in Self.samples.enumerated() {
          let t = sample.angle
          // 三瓣波纹叠加在同一个环形基座上，各圈保持平行，不会疏密不均。
          let shape = 1 + sway * sin(3 * t + phase)
            + 0.020 * sin(3 * t - phase * 0.58 + 1.25)
            + 0.008 * sin(9 * t + phase * 1.15 + 2.1)
          for i in contours.indices {
            let u = Double(i) / Double(rings - 1)
            let r = radius * (0.42 + 0.48 * u) * shape
            let point = CGPoint(x: center.x + sample.x * r, y: center.y + sample.y * r)
            if index == 0 { contours[i].move(to: point) } else { contours[i].addLine(to: point) }
          }
        }
        for i in contours.indices {
          contours[i].closeSubpath()
          let accent = i.isMultiple(of: 6) || i == rings - 1
          let width = max(1 / displayScale, accent ? 0.9 : 0.55)
          ctx.stroke(contours[i], with: ink, lineWidth: width)
        }
      }
    }.overlay {
      GeometryReader { proxy in
        Image(systemName: activity == .listening ? "waveform" : activity == .paused ? "pause.fill" : "sparkles")
          .font(.system(size: min(24, proxy.size.width * 0.24), weight: .medium)).foregroundStyle(.white)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
      .accessibilityHidden(true)
  }
}

// 总览封面的装饰线条。实时输入电平仅由页首声纹呈现。
struct VTSoundRibbon: View {
  var body: some View {
    Canvas { ctx, size in
      let ink = GraphicsContext.Shading.linearGradient(Gradient(colors: [
        Color(red: 0.44, green: 0.81, blue: 0.98), Color(red: 0.68, green: 0.50, blue: 1),
        Color(red: 0.99, green: 0.60, blue: 0.70), Color(red: 1, green: 0.81, blue: 0.54)
      ]), startPoint: .zero, endPoint: CGPoint(x: size.width, y: size.height * 0.35))
      for line in 0..<50 {
        let k = Double(line) / 49
        var path = Path()
        for i in 0...92 {
          let t = Double(i) / 92
          let crest = sin(t * 5.7 + k * 2.6)
          let y = 0.5 + 0.32 * crest * sin(t * .pi) + (k - 0.5) * (0.12 + 0.26 * cos(t * 5))
          let point = CGPoint(x: size.width * t, y: size.height * y)
          if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        ctx.stroke(path, with: ink, lineWidth: line.isMultiple(of: 5) ? 1.1 : 0.55)
      }
    }.accessibilityHidden(true).allowsHitTesting(false)
  }
}

struct VTListeningBackdrop: View {
  var body: some View {
    Canvas { ctx, size in
      let center = CGPoint(x: size.width/2, y: size.height*0.41)
      let rect = Path(CGRect(origin: .zero, size: size))
      ctx.fill(rect, with: .color(Color(red: 0.066, green: 0.071, blue: 0.10)))
      ctx.fill(rect, with: .radialGradient(Gradient(colors: [
        Color(red: 0.26, green: 0.23, blue: 0.42).opacity(0.75), .clear
      ]), center: center, startRadius: 12, endRadius: size.height*1.45))
      for index in 0..<4 {
        let r = size.height * (0.41 + 0.17 * Double(index))
        let orbit = CGRect(x: center.x-r, y: center.y-r, width: 2*r, height: 2*r)
        ctx.stroke(Path(ellipseIn: orbit), with: .color(.white.opacity(0.075-0.012*Double(index))), lineWidth: 0.65)
      }
    }.allowsHitTesting(false).accessibilityHidden(true)
  }
}
