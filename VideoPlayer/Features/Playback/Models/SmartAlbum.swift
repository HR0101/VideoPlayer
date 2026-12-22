import Foundation
import MediaServerKit

// MARK: - スマートアルバムの定義（HR0101/ArkServer#121）
//
// Mac サーバーの `SmartAlbum.swift` と同じ形・同じ評価結果になるように写したもの。
// `/sync` の `smartAlbums` にそのまま載るので，JSON の形（Codable の自動生成）を変えてはいけない。
// 例：`{"id":"…","name":"…","matchMode":"all","conditions":[{"minRating":{"_0":4}}],"updatedAt":…,"isDeleted":false}`

/// 条件の種類「動画 / 画像」。サーバーの `MediaType` と同じ文字列で送る。
enum SmartAlbumMediaType: String, Codable, CaseIterable, Hashable, Sendable {
  case video
  case photo
}

/// 条件の組み合わせ方。
enum SmartAlbumMatchMode: String, Codable, CaseIterable, Hashable, Sendable {
  case all
  case any

  var displayName: String {
    switch self {
    case .all: return "すべて一致"
    case .any: return "いずれかに一致"
    }
  }
}

/// 絞り込みの条件 1 つ。
enum SmartAlbumCondition: Codable, Equatable, Hashable, Sendable {
  case tagContains(String)
  case minRating(Int)
  case maxRating(Int)
  case minDurationSeconds(Double)
  case maxDurationSeconds(Double)
  case isFavorite(Bool)
  case mediaType(SmartAlbumMediaType)
  case filenameContains(String)
}

/// `/sync` で共有するスマートアルバム。削除は `isDeleted` の印（tombstone）で表す。
struct SmartAlbumRule: Codable, Equatable, Identifiable, Hashable, Sendable {
  let id: UUID
  var name: String
  var matchMode: SmartAlbumMatchMode
  var conditions: [SmartAlbumCondition]
  /// 最後に変えた時刻（ミリ秒）。マージでは新しい方を残す。
  var updatedAt: Double
  var isDeleted: Bool

  init(
    id: UUID = UUID(),
    name: String,
    matchMode: SmartAlbumMatchMode = .all,
    conditions: [SmartAlbumCondition],
    updatedAt: Double = Date().timeIntervalSince1970 * 1000,
    isDeleted: Bool = false
  ) {
    self.id = id
    self.name = name
    self.matchMode = matchMode
    self.conditions = conditions
    self.updatedAt = updatedAt
    self.isDeleted = isDeleted
  }

  private enum CodingKeys: String, CodingKey {
    case id, name, matchMode, conditions, updatedAt, isDeleted
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(UUID.self, forKey: .id)
    name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
    matchMode = try c.decodeIfPresent(SmartAlbumMatchMode.self, forKey: .matchMode) ?? .all
    conditions = try c.decodeIfPresent([SmartAlbumCondition].self, forKey: .conditions) ?? []
    updatedAt = try c.decodeIfPresent(Double.self, forKey: .updatedAt) ?? 0
    isDeleted = try c.decodeIfPresent(Bool.self, forKey: .isDeleted) ?? false
  }

  /// 一覧から開くときの仮想アルバム ID（`HOME` や `FAVORITES` と同じく，サーバーは知らない）。
  var virtualAlbumID: String { Self.virtualAlbumIDPrefix + id.uuidString }

  static let virtualAlbumIDPrefix = "SMART:"

  /// 仮想アルバム ID からスマートアルバムの ID を取り出す。スマートアルバムでなければ nil。
  static func ruleID(fromVirtualAlbumID albumID: String) -> UUID? {
    guard albumID.hasPrefix(virtualAlbumIDPrefix) else { return nil }
    return UUID(uuidString: String(albumID.dropFirst(virtualAlbumIDPrefix.count)))
  }
}

// MARK: - 正規化と評価（Mac の `SmartAlbumEvaluator` と同じ規則）

enum SmartAlbumEvaluator {
  /// 前後の空白と先頭の `#` を落とし，中の連続した空白を 1 つにする。空なら nil。
  static func normalizeTag(_ raw: String) -> String? {
    var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    while trimmed.hasPrefix("#") {
      trimmed.removeFirst()
    }
    trimmed = trimmed
      .split(whereSeparator: { $0.isWhitespace })
      .joined(separator: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  /// 正規化して，大文字小文字を区別せずに重複を除く（最初に出た表記を残す）。
  static func normalizeTags(_ rawTags: [String]) -> [String] {
    var seen = Set<String>()
    var result: [String] = []
    for raw in rawTags {
      guard let normalized = normalizeTag(raw) else { continue }
      if seen.insert(normalized.lowercased()).inserted {
        result.append(normalized)
      }
    }
    return result
  }

  static func clampRating(_ rating: Int) -> Int {
    min(max(rating, 0), 5)
  }

  static func matches(
    video: RemoteVideoInfo,
    rule: SmartAlbumRule,
    tags: [String],
    rating: Int,
    isFavorite: Bool
  ) -> Bool {
    guard !rule.isDeleted, !rule.conditions.isEmpty else { return false }

    func evaluate(_ condition: SmartAlbumCondition) -> Bool {
      switch condition {
      case .tagContains(let query):
        guard let normalized = normalizeTag(query) else { return false }
        return tags.contains { $0.localizedStandardContains(normalized) }
      case .minRating(let minStars):
        return clampRating(rating) >= clampRating(minStars)
      case .maxRating(let maxStars):
        return clampRating(rating) <= clampRating(maxStars)
      case .minDurationSeconds(let minSec):
        return video.duration >= minSec
      case .maxDurationSeconds(let maxSec):
        return video.duration <= maxSec
      case .isFavorite(let expected):
        return isFavorite == expected
      case .mediaType(let expectedType):
        return (video.isPhoto ? SmartAlbumMediaType.photo : .video) == expectedType
      case .filenameContains(let query):
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return video.filename.localizedStandardContains(trimmed)
      }
    }

    switch rule.matchMode {
    case .all: return rule.conditions.allSatisfy(evaluate)
    case .any: return rule.conditions.contains(where: evaluate)
    }
  }

  static func filter(
    videos: [RemoteVideoInfo],
    rule: SmartAlbumRule,
    tagsByVideoID: [String: [String]],
    ratingsByVideoID: [String: Int],
    favoriteIDs: Set<String>
  ) -> [RemoteVideoInfo] {
    videos.filter { video in
      matches(
        video: video,
        rule: rule,
        tags: tagsByVideoID[video.id] ?? [],
        rating: ratingsByVideoID[video.id] ?? 0,
        isFavorite: favoriteIDs.contains(video.id)
      )
    }
  }
}

// MARK: - 編集画面用の条件の種類と表示

enum SmartAlbumConditionKind: String, CaseIterable, Identifiable, Hashable, Sendable {
  case tagContains
  case minRating
  case maxRating
  case minDuration
  case maxDuration
  case isFavorite
  case mediaType
  case filenameContains

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .tagContains: return "タグ"
    case .minRating: return "星の数（以上）"
    case .maxRating: return "星の数（以下）"
    case .minDuration: return "長さ（以上）"
    case .maxDuration: return "長さ（以下）"
    case .isFavorite: return "お気に入り"
    case .mediaType: return "種類"
    case .filenameContains: return "ファイル名"
    }
  }

  /// 種類を切り替えたときの初期値。
  var defaultCondition: SmartAlbumCondition {
    switch self {
    case .tagContains: return .tagContains("")
    case .minRating: return .minRating(3)
    case .maxRating: return .maxRating(5)
    case .minDuration: return .minDurationSeconds(60)
    case .maxDuration: return .maxDurationSeconds(600)
    case .isFavorite: return .isFavorite(true)
    case .mediaType: return .mediaType(.video)
    case .filenameContains: return .filenameContains("")
    }
  }
}

extension SmartAlbumCondition {
  var kind: SmartAlbumConditionKind {
    switch self {
    case .tagContains: return .tagContains
    case .minRating: return .minRating
    case .maxRating: return .maxRating
    case .minDurationSeconds: return .minDuration
    case .maxDurationSeconds: return .maxDuration
    case .isFavorite: return .isFavorite
    case .mediaType: return .mediaType
    case .filenameContains: return .filenameContains
    }
  }

  /// 文字が空など，判定しても何にも一致しない条件か。
  var isIncomplete: Bool {
    switch self {
    case .tagContains(let text):
      return SmartAlbumEvaluator.normalizeTag(text) == nil
    case .filenameContains(let text):
      return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    default:
      return false
    }
  }

  /// 一覧に出す，条件の短い説明。
  var summary: String {
    switch self {
    case .tagContains(let text):
      return "タグ「\(SmartAlbumEvaluator.normalizeTag(text) ?? text)」"
    case .minRating(let stars):
      return "★\(SmartAlbumEvaluator.clampRating(stars))以上"
    case .maxRating(let stars):
      return "★\(SmartAlbumEvaluator.clampRating(stars))以下"
    case .minDurationSeconds(let seconds):
      return "\(Self.minutesText(seconds))以上"
    case .maxDurationSeconds(let seconds):
      return "\(Self.minutesText(seconds))以下"
    case .isFavorite(let on):
      return on ? "お気に入り" : "お気に入り以外"
    case .mediaType(let type):
      return type == .video ? "動画" : "画像"
    case .filenameContains(let text):
      return "ファイル名に「\(text.trimmingCharacters(in: .whitespacesAndNewlines))」"
    }
  }

  /// 秒を「90秒」→「1分30秒」，「300秒」→「5分」の形にする。
  static func minutesText(_ seconds: Double) -> String {
    let total = max(0, Int(seconds.rounded()))
    let minutes = total / 60
    let rest = total % 60
    if minutes == 0 { return "\(rest)秒" }
    return rest == 0 ? "\(minutes)分" : "\(minutes)分\(rest)秒"
  }
}

extension SmartAlbumRule {
  /// 条件をまとめた 1 行の説明（「★4以上 かつ タグ「ライブ」」など）。
  var summary: String {
    guard !conditions.isEmpty else { return "条件がありません" }
    let joiner = matchMode == .all ? " かつ " : " または "
    return conditions.map(\.summary).joined(separator: joiner)
  }
}

/// スマートアルバムの編集中の内容。保存してよいかの判定と，保存する形への変換を受け持つ。
struct SmartAlbumDraft: Equatable, Sendable {
  var name: String
  var matchMode: SmartAlbumMatchMode
  var conditions: [SmartAlbumCondition]

  /// 新しく作るときの初期値（よく使う「★4以上」を 1 つ入れておく）。
  init() {
    name = ""
    matchMode = .all
    conditions = [.minRating(4)]
  }

  init(rule: SmartAlbumRule) {
    name = rule.name
    matchMode = rule.matchMode
    conditions = rule.conditions
  }

  /// 保存できない理由。nil なら保存できる。
  var validationMessage: String? {
    if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return "名前を入力してください"
    }
    if conditions.isEmpty {
      return "条件を1つ以上追加してください"
    }
    if conditions.contains(where: \.isIncomplete) {
      return "空欄の条件があります"
    }
    return nil
  }

  /// 保存する形。名前の前後の空白を落とし，タグの条件は付けるときと同じ形にそろえる。
  func makeRule(id: UUID, updatedAt: Double = Date().timeIntervalSince1970 * 1000) -> SmartAlbumRule {
    let cleaned: [SmartAlbumCondition] = conditions.map { condition in
      switch condition {
      case .tagContains(let text):
        return .tagContains(SmartAlbumEvaluator.normalizeTag(text) ?? text)
      case .filenameContains(let text):
        return .filenameContains(text.trimmingCharacters(in: .whitespacesAndNewlines))
      case .minRating(let stars):
        return .minRating(SmartAlbumEvaluator.clampRating(stars))
      case .maxRating(let stars):
        return .maxRating(SmartAlbumEvaluator.clampRating(stars))
      case .minDurationSeconds(let seconds):
        return .minDurationSeconds(max(0, seconds))
      case .maxDurationSeconds(let seconds):
        return .maxDurationSeconds(max(0, seconds))
      default:
        return condition
      }
    }
    return SmartAlbumRule(
      id: id,
      name: name.trimmingCharacters(in: .whitespacesAndNewlines),
      matchMode: matchMode,
      conditions: cleaned,
      updatedAt: updatedAt
    )
  }
}
