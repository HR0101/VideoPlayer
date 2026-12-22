import CoreGraphics
import Foundation

/// 帯に並べる 1 コマ分（帯の左端からの位置と幅はポイント）。
struct FilmstripVisibleTile: Equatable, Sendable {
  let tileIndex: Int
  let x: CGFloat
  let width: CGFloat
}

/// フィルムストリップの時間軸の計算（HR0101/ArkServer#146）。
///
/// 帯の真ん中に再生位置の線を固定し，指でなぞると帯のほうが動く。
/// 帯の幅いっぱいが `span` 秒にあたり，ピンチで `span` を縮める（拡大）・広げる（縮小）。
/// 真ん中を軸に拡大・縮小するので，ピンチしてもいま見ている時刻はずれない。
struct FilmstripTimeline: Equatable, Sendable {
  let duration: Double
  /// コマの間隔（秒）。
  let interval: Double
  let tileCount: Int

  init(duration: Double, interval: Double, tileCount: Int) {
    self.duration = duration.isFinite ? max(duration, 0) : 0
    self.interval = interval.isFinite ? max(interval, 0.25) : 2
    self.tileCount = max(tileCount, 1)
  }

  init(manifest: FilmstripManifest) {
    self.init(duration: manifest.duration, interval: manifest.interval, tileCount: manifest.tileCount)
  }

  // MARK: 拡大・縮小

  /// いちばん縮めたとき（動画全体が帯の幅に入る）。
  var maximumSpan: Double { max(duration, interval) }

  /// いちばん拡大したとき。コマ 4 枚か 8 秒の広いほう（動画が短ければ全体）。
  var minimumSpan: Double { min(max(interval * 4, 8), maximumSpan) }

  /// 開いた直後。5 分までの動画は全体，それより長ければ 5 分ぶん。
  var defaultSpan: Double { clampSpan(min(duration, 300)) }

  func clampSpan(_ span: Double) -> Double {
    guard span.isFinite else { return maximumSpan }
    return min(max(span, minimumSpan), maximumSpan)
  }

  func clampTime(_ seconds: Double) -> Double {
    guard seconds.isFinite else { return 0 }
    return min(max(seconds, 0), duration)
  }

  /// ピンチの倍率（広げると 1 より大きい）で，ピンチを始めたときの `baseSpan` から拡大する。
  func zoomedSpan(from baseSpan: Double, magnification: CGFloat) -> Double {
    guard magnification.isFinite, magnification > 0 else { return clampSpan(baseSpan) }
    return clampSpan(baseSpan / Double(magnification))
  }

  /// 帯に見えている時間の窓。真ん中が `center`。動画の端では窓が動画の外にはみ出す（はみ出した所は空ける）。
  func window(center: Double, span: Double) -> ClosedRange<Double> {
    let s = clampSpan(span)
    let c = clampTime(center)
    return (c - s / 2)...(c + s / 2)
  }

  // MARK: 指の動き → 時刻

  /// なぞり始めの時刻 `startSeconds` から，指を `translation` ポイント動かしたときの時刻。
  /// 指を左へ動かす（帯を左へ送る）と先へ進む。
  func seconds(draggingFrom startSeconds: Double, translation: CGFloat, width: CGFloat, span: Double) -> Double {
    guard width > 0, translation.isFinite else { return clampTime(startSeconds) }
    let secondsPerPoint = clampSpan(span) / Double(width)
    return clampTime(startSeconds - Double(translation) * secondsPerPoint)
  }

  /// 帯の `x` ポイントの所の時刻（タップした所へ飛ぶとき）。
  func seconds(atX x: CGFloat, width: CGFloat, center: Double, span: Double) -> Double {
    guard width > 0, x.isFinite else { return clampTime(center) }
    let range = window(center: center, span: span)
    let fraction = Double(x / width)
    return clampTime(range.lowerBound + fraction * (range.upperBound - range.lowerBound))
  }

  /// VoiceOver で 1 回上下にスワイプしたときに動かす秒数。拡大していれば細かく，縮めていれば大きく。
  func accessibilityStep(span: Double) -> Double {
    max(interval, (clampSpan(span) / 10).rounded())
  }

  // MARK: 並べるコマ

  /// 窓に入るコマを，1 枚が `minimumTileWidth` ポイントより細くならないよう間引いて返す。
  /// 間引くときは通し番号を間引きの幅の倍数にそろえるので，なぞっても並ぶコマが入れ替わってちらつかない。
  func visibleTiles(center: Double, span: Double, width: CGFloat, minimumTileWidth: CGFloat) -> [FilmstripVisibleTile] {
    guard width > 0, minimumTileWidth > 0 else { return [] }
    let range = window(center: center, span: span)
    let pointsPerSecond = Double(width) / (range.upperBound - range.lowerBound)
    let tilePoints = interval * pointsPerSecond
    let step = max(1, Int((Double(minimumTileWidth) / tilePoints).rounded(.up)))

    let lowestIndex = max(0, Int((max(range.lowerBound, 0) / interval).rounded(.down)))
    let first = lowestIndex / step * step
    let last = min(tileCount - 1, Int((max(range.upperBound, 0) / interval).rounded(.down)))
    guard first <= last else { return [] }

    // 長さ 0 の動画でも 1 コマは見せたいので，終わりは少なくとも 1 間隔ぶんとる。
    let end = max(duration, interval)
    var tiles: [FilmstripVisibleTile] = []
    for index in stride(from: first, through: last, by: step) {
      let start = Double(index) * interval
      let stop = min(Double(index + step) * interval, end)
      guard stop > start else { continue }
      tiles.append(
        FilmstripVisibleTile(
          tileIndex: index,
          x: CGFloat((start - range.lowerBound) * pointsPerSecond),
          width: CGFloat((stop - start) * pointsPerSecond)
        )
      )
    }
    return tiles
  }

  /// `seconds` の帯の上の位置（ポイント）。目盛りなどを置くのに使う。
  func x(ofSeconds seconds: Double, width: CGFloat, center: Double, span: Double) -> CGFloat {
    let range = window(center: center, span: span)
    return CGFloat((seconds - range.lowerBound) / (range.upperBound - range.lowerBound)) * width
  }
}

/// 時刻の表示（`1:02:03` / `2:03`）。拡大して細かく合わせているときは 10 分の 1 秒まで出す。
enum FilmstripTimeFormat {
  static func text(_ seconds: Double, showsTenths: Bool = false) -> String {
    guard seconds.isFinite else { return "0:00" }
    let clamped = max(seconds, 0)
    let total = Int(clamped.rounded(.down))
    let hours = total / 3_600
    let minutes = total % 3_600 / 60
    let secs = total % 60
    var text = hours > 0
      ? String(format: "%d:%02d:%02d", hours, minutes, secs)
      : String(format: "%d:%02d", minutes, secs)
    if showsTenths {
      let tenths = min(Int(((clamped - Double(total)) * 10).rounded(.down)), 9)
      text += ".\(tenths)"
    }
    return text
  }

  /// VoiceOver 用（「1時間2分3秒」）。
  static func spoken(_ seconds: Double) -> String {
    guard seconds.isFinite else { return "0秒" }
    let total = max(Int(seconds.rounded(.down)), 0)
    let hours = total / 3_600
    let minutes = total % 3_600 / 60
    let secs = total % 60
    var parts: [String] = []
    if hours > 0 { parts.append("\(hours)時間") }
    if hours > 0 || minutes > 0 { parts.append("\(minutes)分") }
    parts.append("\(secs)秒")
    return parts.joined()
  }
}
