import Foundation

// MARK: - 手元の端末との連携の純粋な計算
//
// ブラウザ UI の Mac リモコン（ArkServer の `client.js` の companion-core）と同じ計算を Swift に移したもの。
// 定数もそろえてあるので，片方を変えたらもう片方も合わせる。

/// Mac の再生位置を，手元の時計で推定する（HR0101/ArkServer#147・#152）。
enum CompanionClock {
  /// 応答を受け取ってから進める上限（秒）。通信が止まったときに，どこまでも進めない。
  static let maxExtrapolationSeconds = 3.0

  /// 応答から `sinceResponseSeconds` たった今の，Mac の再生位置（秒）。
  /// サーバーの `mediaTime` は応答した時点の位置なので，届くまでの時間（往復の半分）と，受け取ってからの時間だけ進める。
  /// 止まっていれば進めない。A-B ループの終わりと動画の長さを越えない（折り返しは Mac が行う）。
  static func macTime(
    state: CompanionState,
    roundTripSeconds: Double,
    sinceResponseSeconds: Double
  ) -> Double {
    let media = state.mediaTime.isFinite ? state.mediaTime : 0
    guard state.isPlaying else { return max(0, media) }
    let rate = state.rate.isFinite && state.rate > 0 ? state.rate : 1
    let elapsed = min(
      nonNegative(roundTripSeconds) / 2 + nonNegative(sinceResponseSeconds),
      maxExtrapolationSeconds
    )
    var time = media + elapsed * rate
    if let loop = state.abLoop, media <= loop.upperBound { time = min(time, loop.upperBound) }
    if state.duration.isFinite, state.duration > 0 { time = min(time, state.duration) }
    return max(0, time)
  }

  static func nonNegative(_ value: Double) -> Double {
    value.isFinite ? max(0, value) : 0
  }
}

/// 再生位置に出ている字幕を探す（HR0101/ArkServer#147）。
enum CompanionCueSearch {
  /// サーバーの字幕を画面に出す形にそろえる：壊れた行を捨て，ループの区間を直し，開始の昇順に並べる。
  static func sanitized(_ cues: [CompanionCue]) -> [CompanionCue] {
    cues.compactMap { cue -> CompanionCue? in
      guard cue.start.isFinite, cue.end.isFinite, cue.end >= cue.start else { return nil }
      let loopStart = cue.loopStart.isFinite ? cue.loopStart : cue.start
      let loopEnd = cue.loopEnd.isFinite && cue.loopEnd > loopStart ? cue.loopEnd : cue.end
      return CompanionCue(
        index: cue.index, start: cue.start, end: cue.end, primary: cue.primary,
        secondary: cue.secondary?.isEmpty == true ? nil : cue.secondary,
        loopStart: loopStart, loopEnd: loopEnd > loopStart ? loopEnd : loopStart + 0.5
      )
    }
    .sorted { $0.start < $1.start }
  }

  /// 再生位置 `time` に出ている字幕の位置（配列の添字）。重なっていれば，あとから始まったもの。無ければ nil。
  /// `cues` は開始の昇順。
  static func index(in cues: [CompanionCue], at time: Double) -> Int? {
    guard time.isFinite, !cues.isEmpty else { return nil }
    // 開始が time 以下の最後の字幕を二分探索で探す
    var low = 0
    var high = cues.count - 1
    var found = -1
    while low <= high {
      let mid = (low + high) / 2
      if cues[mid].start <= time {
        found = mid
        low = mid + 1
      } else {
        high = mid - 1
      }
    }
    // 重なった字幕に備えて，少しだけさかのぼる
    var i = found
    var steps = 0
    while i >= 0, steps < 8 {
      if cues[i].end > time { return i }
      i -= 1
      steps += 1
    }
    return nil
  }
}

/// 「今の位置を A / B にする」で決める A-B ループの区間（HR0101/ArkServer#147）。
enum CompanionABSelection {
  /// サーバー（`CompanionLens.minimumLoopSeconds`）と同じ，A-B ループの最短の長さ（秒）。
  static let minimumLoopSeconds = 0.5

  /// A と B から区間を作る。B が A より前なら入れ替える。短すぎる・位置が分からないなら nil。
  /// - Parameter duration: 動画の長さ。分からなければ 0 以下（上限で切らない）。
  static func range(a: Double, b: Double, duration: Double) -> ClosedRange<Double>? {
    guard a.isFinite, b.isFinite else { return nil }
    var lower = max(0, min(a, b))
    var upper = max(0, max(a, b))
    if duration.isFinite, duration > 0 {
      lower = min(lower, duration)
      upper = min(upper, duration)
    }
    guard upper - lower >= minimumLoopSeconds else { return nil }
    return lower...upper
  }
}

/// 「手元で聴く」（HR0101/ArkServer#152）で，手元の音声を Mac の位置に寄せるための計算。
enum WhisperSync {
  /// Mac の位置を問い合わせる間隔（秒）。
  static let pollIntervalSeconds = 1.0
  /// これより大きくずれたら，なめらかに寄せずに飛ぶ。
  static let seekThresholdSeconds = 0.35
  /// これより小さなずれは直さない（速度を揺らさない）。
  static let deadbandSeconds = 0.02
  /// ずれ 1 秒あたりの速度の補正。
  static let rateGain = 0.5
  static let minimumRateFactor = 0.98
  static let maximumRateFactor = 1.02
  /// イヤホンの遅れの手動補正の上限（ミリ秒）。
  static let offsetLimitMilliseconds = 500.0

  /// 手動補正を範囲に収める（壊れた値は 0）。
  static func clampedOffset(_ milliseconds: Double) -> Double {
    guard milliseconds.isFinite else { return 0 }
    return min(offsetLimitMilliseconds, max(-offsetLimitMilliseconds, milliseconds))
  }

  /// 手元の音声が合わせるべき位置（秒）。状態を受け取るまでにかかった時間（往復の半分と，受け取ってからの時間）だけ進め，
  /// イヤホンの遅れの補正（ミリ秒。正の値は音を先に出す）を足す。位置が分からなければ nil。
  static func target(
    state: CompanionState,
    roundTripSeconds: Double,
    sinceResponseSeconds: Double,
    offsetMilliseconds: Double
  ) -> Double? {
    guard state.mediaTime.isFinite else { return nil }
    let rate = state.rate.isFinite && state.rate > 0 ? state.rate : 1
    var target = state.mediaTime
    if state.isPlaying {
      target += (CompanionClock.nonNegative(roundTripSeconds) / 2 + CompanionClock.nonNegative(sinceResponseSeconds)) * rate
    }
    target += clampedOffset(offsetMilliseconds) / 1000
    if state.duration.isFinite, state.duration > 0 { target = min(target, state.duration) }
    return max(0, target)
  }

  /// 手元の音声をどう合わせるか。
  struct Plan: Equatable, Sendable {
    /// Mac が止まっているので，手元も止める。
    let pause: Bool
    /// 飛ぶ先（秒）。飛ばなくてよければ nil。
    let seekTo: Double?
    /// 手元の再生速度。
    let rate: Double
  }

  /// 大きくずれていれば飛び，小さなずれは速度を 0.98〜1.02 倍の範囲で変えて寄せる。
  static func plan(target: Double, local: Double, macRate: Double, isPlaying: Bool) -> Plan {
    let base = macRate.isFinite && macRate > 0 ? macRate : 1
    let error = target - local
    let far = !error.isFinite || abs(error) > seekThresholdSeconds
    guard isPlaying else { return Plan(pause: true, seekTo: far ? target : nil, rate: base) }
    if far { return Plan(pause: false, seekTo: target, rate: base) }
    if abs(error) < deadbandSeconds { return Plan(pause: false, seekTo: nil, rate: base) }
    let factor = min(maximumRateFactor, max(minimumRateFactor, 1 + error * rateGain))
    return Plan(pause: false, seekTo: nil, rate: base * factor)
  }
}

/// 「手元で聴く」でサーバーに名乗る端末 ID（英数字と `-` `_` の 1〜64 文字）。
enum CompanionDeviceID {
  static func isValid(_ id: String) -> Bool {
    !id.isEmpty && id.count <= 64
      && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
  }

  /// 保存してあるものが正しい形ならそれを使い，だめなら `randomPart` から作る。
  static func resolve(saved: String?, randomPart: String) -> String {
    if let saved, isValid(saved) { return saved }
    let cleaned = randomPart.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
    return String(("ios-" + cleaned).prefix(64))
  }
}
