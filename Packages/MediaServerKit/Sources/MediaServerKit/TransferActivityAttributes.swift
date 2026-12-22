#if os(iOS) && canImport(ActivityKit)
import ActivityKit
import Foundation

/// 送り受けの進み具合を，Dynamic Island とロック画面に出すための中身（ライブアクティビティ）。
/// アプリと，表示を受け持つウィジェット拡張の両方から使うので，共有のパッケージに置く。
///
/// アプリが裏で止まっている間は表示を更新できないので，見積もった終わりの時刻（`estimatedEnd`）に向けて，
/// 表示側がバーを自動で進める（`progressStart`〜`estimatedEnd`）。アプリが動いている間は実際の値に合わせ直す。
public struct TransferActivityAttributes: ActivityAttributes {
  public struct ContentState: Codable, Hashable, Sendable {
    /// 0〜1（最後に分かった値）
    public var fraction: Double
    /// 「Macへ送っています」など
    public var title: String
    /// 「3/10 · 120 MB / 300 MB」など
    public var detail: String
    /// アップロードだけなら true（矢印の向きに使う）
    public var isUpload: Bool
    /// バーを自動で進めるときの始まり（今の割合に当たるよう，過去にずらした時刻）
    public var progressStart: Date?
    /// 見積もった終わりの時刻（分からなければ nil）
    public var estimatedEnd: Date?
    /// 全部終わった
    public var isFinished: Bool
    public var failedCount: Int

    public init(
      fraction: Double, title: String, detail: String, isUpload: Bool,
      progressStart: Date?, estimatedEnd: Date?, isFinished: Bool, failedCount: Int
    ) {
      self.fraction = fraction
      self.title = title
      self.detail = detail
      self.isUpload = isUpload
      self.progressStart = progressStart
      self.estimatedEnd = estimatedEnd
      self.isFinished = isFinished
      self.failedCount = failedCount
    }

    /// 画面に出す割合（%）。
    public var percentText: String { "\(Int((fraction * 100).rounded(.down)))%" }
  }

  public init() {}
}
#endif
