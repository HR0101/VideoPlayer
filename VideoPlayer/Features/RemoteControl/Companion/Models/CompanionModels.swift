import Foundation

// MARK: - 手元の端末との連携（HR0101/ArkServer#147・#152・#153）の通信の形
//
// Mac サーバーの `/remote/companion/...` の JSON。サーバー側の `CompanionStateResponse` /
// `CompanionLensSubtitles` / `LiveReactionNote` などと同じ形にそろえる（サーバーが送らない値はキーごと省かれる）。

/// `GET /remote/companion/state` の応答。
struct CompanionState: Codable, Equatable, Sendable {
  let isAvailable: Bool
  let videoID: String?
  /// サーバーが応答した時点まで進めた，Mac の再生位置（秒）。
  let mediaTime: Double
  let duration: Double
  let isPlaying: Bool
  let rate: Double
  let isMuted: Bool
  let abLoopStart: Double?
  let abLoopEnd: Double?
  let isSubtitleOverlayHidden: Bool
  /// 「手元で聴く」を使っている端末の数。
  let listenerCount: Int
  /// 応答した時刻（1970 年からの秒）。
  let serverTime: Double

  /// A-B ループ中なら，その区間。
  var abLoop: ClosedRange<Double>? {
    guard let abLoopStart, let abLoopEnd, abLoopStart.isFinite, abLoopEnd.isFinite, abLoopEnd >= abLoopStart else {
      return nil
    }
    return abLoopStart...abLoopEnd
  }
}

/// 手元に出す字幕 1 行（対訳があれば 2 言語）。
struct CompanionCue: Codable, Equatable, Identifiable, Sendable {
  let index: Int
  let start: Double
  let end: Double
  let primary: String
  /// 同じ時間に出ている，もう一方の言語の字幕。
  let secondary: String?
  /// この行をタップしたときに A-B ループする区間（サーバーが前後に余白を足したもの）。
  let loopStart: Double
  let loopEnd: Double

  var id: Int { index }
}

/// `GET /remote/companion/subtitles` の応答。
struct CompanionSubtitles: Codable, Equatable, Sendable {
  let videoID: String?
  let primaryName: String?
  let secondaryName: String?
  let cues: [CompanionCue]

  static let empty = CompanionSubtitles(videoID: nil, primaryName: nil, secondaryName: nil, cues: [])

  /// 対訳の字幕ファイルがあるか。
  var isBilingual: Bool { secondaryName != nil }
}

/// `POST /remote/companion/command` の本文。値が壊れたものは作れないよう，作り方を絞る。
struct CompanionCommand: Encodable, Equatable, Sendable {
  enum Action: String, Encodable, Sendable {
    case setABLoop
    case clearABLoop
    case setSubtitleOverlayHidden
  }

  let action: Action
  private(set) var start: Double?
  private(set) var end: Double?
  private(set) var hidden: Bool?

  private init(action: Action, start: Double? = nil, end: Double? = nil, hidden: Bool? = nil) {
    self.action = action
    self.start = start
    self.end = end
    self.hidden = hidden
  }

  /// `start`〜`end`（秒）で A-B ループする。サーバーが断る形（負・逆順・有限でない）は nil（送らない）。
  static func setABLoop(start: Double, end: Double) -> CompanionCommand? {
    guard start.isFinite, end.isFinite, start >= 0, end > start else { return nil }
    return CompanionCommand(action: .setABLoop, start: start, end: end)
  }

  static let clearABLoop = CompanionCommand(action: .clearABLoop)

  /// Mac の画面の外部字幕の重ね表示を消す（true）か，戻す。
  static func setSubtitleOverlayHidden(_ hidden: Bool) -> CompanionCommand {
    CompanionCommand(action: .setSubtitleOverlayHidden, hidden: hidden)
  }
}

/// `POST /remote/companion/listen` の本文。
struct CompanionListenRequest: Encodable, Equatable, Sendable {
  let deviceID: String
  let active: Bool
}

/// `POST /remote/companion/listen` の応答。
struct CompanionListenResponse: Codable, Equatable, Sendable {
  let listenerCount: Int
  let isMuted: Bool
}

/// `GET /remote/companion/reactions` の要素。
struct CompanionReactionNote: Codable, Equatable, Identifiable, Sendable {
  let id: UUID
  let videoID: String
  /// 送った人の名前（空なら名前なし）。
  let author: String
  /// サーバーが受け取ったときの，Mac の再生位置（秒）。
  let timestampSeconds: Double
  let emoji: String
  let message: String
  /// 受け取った時刻（1970 年からの秒）。
  let createdAt: Double
}

/// `POST /remote/companion/reactions` の本文。
struct CompanionReactionRequest: Encodable, Equatable, Sendable {
  /// 選べる絵文字。サーバーの `LiveReactionDeck.allowedEmoji` と同じ並び（それ以外は 400 になる）。
  static let allowedEmoji = ["👍", "😂", "😮", "😢", "❤️", "👏", "🔥", "❓"]
  static let maxMessageLength = 80
  static let maxAuthorLength = 24

  let emoji: String
  let message: String
  let author: String

  /// 選べない絵文字なら nil（送らない）。ひとことと名前は，改行を空白にして前後の空白を除き，上限の文字数で切る。
  init?(emoji: String, message: String?, author: String?) {
    guard Self.allowedEmoji.contains(emoji) else { return nil }
    self.emoji = emoji
    self.message = Self.tidy(message, maxLength: Self.maxMessageLength)
    self.author = Self.tidy(author, maxLength: Self.maxAuthorLength)
  }

  static func tidy(_ text: String?, maxLength: Int) -> String {
    let flattened = (text ?? "")
      .components(separatedBy: .newlines)
      .joined(separator: " ")
      .replacingOccurrences(of: "\t", with: " ")
      .trimmingCharacters(in: .whitespaces)
    return String(flattened.prefix(maxLength))
  }
}
