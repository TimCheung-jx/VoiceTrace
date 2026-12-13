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
  private let spectrum = Gradient(colors: [
    Color(red: 0.80, green: 0.66, blue: 1), Color(red: 0.41, green: 0.78, blue: 1),
    Color(red: 0.51, green: 0.92, blue: 0.79), Color(red: 0.98, green: 0.83, blue: 0.60),
    Color(red: 0.80, green: 0.66, blue: 1)
  ])
  var body: some View {
    let active = activity != .paused && !reduceMotion
    TimelineView(.animation(minimumInterval: activity == .ready ? 1.0 / 12 : 1.0 / 24, paused: !active)) { tick in
      Canvas { ctx, size in
        let radius = min(size.width, size.height) / 2
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let phase = active ? tick.date.timeIntervalSinceReferenceDate * activity.speed : 0
        let amplitude = activity == .listening && !reduceMotion ? min(1, max(0, Double(level))) : 0
        func contour(_ base: Double, _ ripple: Double, _ shift: Double) -> Path {
          var path = Path()
          for i in 0..<120 {
            let t = Double(i) * .pi / 60
            let wave = 0.62 * sin(3*t + phase + shift) + 0.38 * sin(5*t - phase*0.7 + shift)
            let r = radius * (base + ripple * wave)
            let point = CGPoint(x: center.x + cos(t)*r, y: center.y + sin(t)*r)
            if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
          }
          path.closeSubpath()
          return path
        }
        let ink = GraphicsContext.Shading.conicGradient(spectrum, center: center)
        var haze = ctx
        haze.opacity = 0.26
        haze.addFilter(.blur(radius: radius*0.085))
        haze.stroke(contour(0.72, 0.15, 1), with: ink, lineWidth: radius*0.16)
        for shell in 0..<4 {
          let k = Double(shell)
          var veil = contour(0.77 + k*0.018, 0.08 + amplitude*0.11, k*0.75)
          veil.addPath(contour(0.57 + k*0.015, 0.075, k*0.5 + 0.8))
          var layer = ctx
          layer.opacity = 0.17 + k*0.055
          layer.fill(veil, with: ink, style: FillStyle(eoFill: true))
        }
        var band = contour(0.79, 0.095 + amplitude*0.12, 0)
        band.addPath(contour(0.62, 0.052 + amplitude*0.06, 0.6))
        ctx.fill(band, with: ink, style: FillStyle(eoFill: true))
        ctx.stroke(contour(0.79, 0.095 + amplitude*0.12, 0), with: .color(.white.opacity(0.45)), lineWidth: 0.75)
      }
    }.overlay { Image(systemName: activity == .listening ? "waveform" : activity == .paused ? "pause.fill" : "sparkles")
      .font(.system(size: 24, weight: .medium)).foregroundStyle(.white) }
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
