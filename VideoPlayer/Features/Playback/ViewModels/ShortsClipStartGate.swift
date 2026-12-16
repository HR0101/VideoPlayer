import AVFoundation
import Foundation

/// ショートは元の動画の途中から切り出して再生する。読み込めた直後に覆いを外すと，
/// 切り出した位置へ移る前の「元の動画の最初の画面」が一瞬映る。
/// そこで，切り出した位置から実際に動き出したのを見届けてから覆いを外す（遅くとも `timeout` 秒で外す）。
@MainActor
final class ShortsClipStartGate {
  private var token: Any?
  private weak var player: AVPlayer?
  private var timeoutTask: Task<Void, Never>?
  private let timeout: TimeInterval

  init(timeout: TimeInterval = 1.5) {
    self.timeout = timeout
  }

  /// `start`（移った先の時刻）から少し進んだら `reveal` を 1 回だけ呼ぶ。
  func reveal(after player: AVPlayer, startsFrom start: CMTime, reveal: @escaping @MainActor () -> Void) {
    cancel()
    self.player = player
    var fired = false
    let fire: @MainActor () -> Void = { [weak self] in
      guard !fired else { return }
      fired = true
      self?.cancel()
      reveal()
    }
    // 1 コマ分（約 1/30 秒）進んだら，切り出した位置の絵が出ている。
    let boundary = CMTimeAdd(start, CMTime(value: 1, timescale: 30))
    token = player.addBoundaryTimeObserver(forTimes: [NSValue(time: boundary)], queue: .main) {
      MainActor.assumeIsolated { fire() }
    }
    timeoutTask = Task { [timeout] in
      try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
      if !Task.isCancelled { fire() }
    }
  }

  func cancel() {
    if let token, let player { player.removeTimeObserver(token) }
    token = nil
    timeoutTask?.cancel()
    timeoutTask = nil
  }
}
