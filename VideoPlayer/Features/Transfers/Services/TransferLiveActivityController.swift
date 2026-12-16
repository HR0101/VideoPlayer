import ActivityKit
import Foundation
import MediaServerKit
import UIKit

/// 送り受けの進み具合を Dynamic Island とロック画面に出す（ライブアクティビティ）。
///
/// - 始められるのは，アプリが表にいるときだけ（iOS の決まり）。送り始めたときに始める。
/// - アプリが動いている間は 1 秒ごとに実際の割合に合わせる。裏に回ったあとも，iOS が許す間（30 秒ほど）は合わせ続ける。
/// - アプリが止まっている間は更新できないので，見積もった終わりの時刻に向けて，表示側がバーを自動で進める。
///   OS が送り受けの結果を届けにアプリを起こしたときに，また実際の値に合わせる。
/// - 全部終わったら「完了」を数秒出して閉じる。
@MainActor
final class TransferLiveActivityController {
  private var activity: Activity<TransferActivityAttributes>?
  private var lastSent: TransferActivityAttributes.ContentState?
  private var lastSentAt = Date.distantPast
  private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
  private var observers: [NSObjectProtocol] = []

  init() {
    // 前に開いていたもの（アプリが閉じられて残ったもの）を引き継ぐ。
    activity = Activity<TransferActivityAttributes>.activities.first
    observers.append(NotificationCenter.default.addObserver(
      forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.keepUpdatingBriefly() }
    })
  }

  /// 全体の進み具合を表示に反映する。
  func update(summary: TransferSummary, remainingSeconds: Double?) {
    if summary.isIdle {
      finish(summary: summary)
      return
    }
    let state = Self.makeState(summary: summary, remainingSeconds: remainingSeconds, now: Date())
    if let activity {
      // 1 秒に 1 回まで，かつ見た目が変わるときだけ送る（iOS が更新の回数を絞るため）。
      guard Date().timeIntervalSince(lastSentAt) >= 1, state != lastSent else { return }
      send(state, to: activity)
    } else {
      start(with: state)
    }
  }

  private func start(with state: TransferActivityAttributes.ContentState) {
    guard ActivityAuthorizationInfo().areActivitiesEnabled,
          UIApplication.shared.applicationState == .active else { return }
    do {
      activity = try Activity.request(
        attributes: TransferActivityAttributes(),
        content: ActivityContent(state: state, staleDate: nil)
      )
      lastSent = state
      lastSentAt = Date()
    } catch {
      // 出せなくても送り受けは続ける（画面の下の帯で分かる）。
    }
  }

  private func send(_ state: TransferActivityAttributes.ContentState, to activity: Activity<TransferActivityAttributes>) {
    lastSent = state
    lastSentAt = Date()
    Task { await activity.update(ActivityContent(state: state, staleDate: nil)) }
  }

  private func finish(summary: TransferSummary) {
    guard let activity else { return }
    self.activity = nil
    lastSent = nil
    let final = TransferActivityAttributes.ContentState(
      fraction: 1,
      title: summary.failed > 0 ? "\(summary.failed) 件が失敗しました" : "送り受けが終わりました",
      detail: summary.finished > 0 ? "\(summary.finished) 件" : "",
      isUpload: summary.uploads >= summary.downloads,
      progressStart: nil, estimatedEnd: nil, isFinished: true, failedCount: summary.failed
    )
    Task {
      await activity.end(
        ActivityContent(state: final, staleDate: nil),
        dismissalPolicy: .after(Date().addingTimeInterval(5))
      )
    }
    endBackgroundTask()
  }

  /// 裏に回ったあとも，iOS が許す間は表示を合わせ続ける（その間にアプリは止められない）。
  private func keepUpdatingBriefly() {
    guard activity != nil, backgroundTask == .invalid else { return }
    backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "TransferLiveActivity") { [weak self] in
      MainActor.assumeIsolated { self?.endBackgroundTask() }
    }
  }

  private func endBackgroundTask() {
    guard backgroundTask != .invalid else { return }
    UIApplication.shared.endBackgroundTask(backgroundTask)
    backgroundTask = .invalid
  }

  /// 表示する中身を作る。見積もりがあれば，今の割合に当たるよう始まりを過去にずらして，表示側がバーを進められるようにする。
  static func makeState(summary: TransferSummary, remainingSeconds: Double?, now: Date) -> TransferActivityAttributes.ContentState {
    let fraction = summary.fraction
    var start: Date?
    var end: Date?
    if let remaining = remainingSeconds, remaining > 0, fraction < 1 {
      let total = remaining / max(0.0001, 1 - fraction)
      start = now.addingTimeInterval(-fraction * total)
      end = now.addingTimeInterval(remaining)
    }
    return TransferActivityAttributes.ContentState(
      fraction: fraction,
      title: TransferText.title(summary),
      detail: summary.bytesTotal > 0
        ? "\(TransferText.bytes(summary.bytesDone)) / \(TransferText.bytes(summary.bytesTotal))"
        : "\(summary.finished)/\(summary.active + summary.finished) 件",
      isUpload: summary.downloads == 0,
      progressStart: start,
      estimatedEnd: end,
      isFinished: false,
      failedCount: summary.failed
    )
  }
}
