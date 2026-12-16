import Foundation
import MediaServerKit

/// スワイプで決めた 1 枚の行き先（#132）。
enum SwipeSortDecision: Equatable, Sendable {
  /// 右: そのまま残す
  case keep
  /// 左: アプリ内のゴミ箱へ（あとで戻せる）
  case trash
  /// 上: お気に入りに追加して残す
  case favorite
  /// 下: 別のアルバムへ移す
  case move(albumID: String)
}

/// 仕分けの 1 枚。差分の束から作ったときは，どの束の何本目かを持つ。
struct SwipeSortCard: Identifiable, Equatable, Sendable {
  struct Group: Equatable, Sendable {
    let id: String
    let position: Int
    let count: Int
    /// 束のほかの動画（見比べるために小さく並べる）。
    let siblingIDs: [String]
  }

  var id: String { video.id }
  let video: RemoteVideoInfo
  let group: Group?
}

/// 1 枚ずつ行き先を決めていく。決めた順に積むので，戻すと 1 枚前に戻る。
/// この段階ではサーバーに何も送らない（最後にまとめて `plan` を反映する）。
struct SwipeSortSession: Equatable, Sendable {
  let cards: [SwipeSortCard]
  private(set) var decisions: [SwipeSortDecision] = []

  var currentIndex: Int { decisions.count }
  var current: SwipeSortCard? { cards.indices.contains(currentIndex) ? cards[currentIndex] : nil }
  var isFinished: Bool { currentIndex >= cards.count }
  var canUndo: Bool { !decisions.isEmpty }

  init(cards: [SwipeSortCard]) {
    self.cards = cards
  }

  /// アルバムの中身を仕分ける（同じ ID が 2 回来ても 1 枚にする）。
  static func album(_ videos: [RemoteVideoInfo]) -> SwipeSortSession {
    var seen = Set<String>()
    let cards = videos
      .filter { seen.insert($0.id).inserted }
      .map { SwipeSortCard(video: $0, group: nil) }
    return SwipeSortSession(cards: cards)
  }

  /// 差分の束ごとに仕分ける。動画が見つからない分は飛ばし，2 本に満たない束は外す。
  /// 1 本の動画が 2 つの束に入っていても，最初の束でだけ出す（同じ動画を 2 回決めさせない）。
  static func variants(_ groups: [RemoteVariantGroup], videos: [RemoteVideoInfo]) -> SwipeSortSession {
    let byID = Dictionary(videos.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var seen = Set<String>()
    var cards: [SwipeSortCard] = []
    for group in groups {
      let items = group.videoIDs.compactMap { byID[$0] }.filter { !seen.contains($0.id) }
      var unique = Set<String>()
      let members = items.filter { unique.insert($0.id).inserted }
      guard members.count >= 2 else { continue }
      for (index, video) in members.enumerated() {
        seen.insert(video.id)
        let info = SwipeSortCard.Group(
          id: group.id, position: index + 1, count: members.count,
          siblingIDs: members.map(\.id).filter { $0 != video.id }
        )
        cards.append(SwipeSortCard(video: video, group: info))
      }
    }
    return SwipeSortSession(cards: cards)
  }

  mutating func decide(_ decision: SwipeSortDecision) {
    guard !isFinished else { return }
    decisions.append(decision)
  }

  /// 1 枚前に戻す。戻した 1 枚を返す。
  @discardableResult
  mutating func undo() -> SwipeSortCard? {
    guard canUndo else { return nil }
    decisions.removeLast()
    return current
  }

  /// ここまでに決めた分を，サーバーへ反映する形にまとめる。
  var plan: SwipeSortPlan {
    var plan = SwipeSortPlan()
    var trashedByGroup: [String: Int] = [:]
    for (card, decision) in zip(cards, decisions) {
      switch decision {
      case .keep:
        plan.keepCount += 1
      case .favorite:
        plan.favoriteIDs.append(card.id)
      case .trash:
        plan.trashIDs.append(card.id)
        if let group = card.group { trashedByGroup[group.id, default: 0] += 1 }
      case let .move(albumID):
        if let index = plan.moves.firstIndex(where: { $0.albumID == albumID }) {
          plan.moves[index].videoIDs.append(card.id)
        } else {
          plan.moves.append(.init(albumID: albumID, videoIDs: [card.id]))
        }
      }
    }
    // 束の全部をゴミ箱に入れようとしているものは，反映の前に知らせる。
    var seenGroups = Set<String>()
    for card in cards {
      guard let group = card.group, seenGroups.insert(group.id).inserted else { continue }
      if trashedByGroup[group.id] == group.count { plan.fullyTrashedGroupIDs.append(group.id) }
    }
    return plan
  }
}

/// 仕分けの結果のうち，サーバーやお気に入りに反映するもの。
struct SwipeSortPlan: Equatable, Sendable {
  struct Move: Equatable, Sendable {
    let albumID: String
    var videoIDs: [String]
  }

  var keepCount = 0
  var favoriteIDs: [String] = []
  var moves: [Move] = []
  var trashIDs: [String] = []
  /// 中の動画を全部ゴミ箱に入れる差分の束（1 本も残らない）。
  var fullyTrashedGroupIDs: [String] = []

  /// 反映するものが無い（残すだけ）。
  var isEmpty: Bool { favoriteIDs.isEmpty && moves.isEmpty && trashIDs.isEmpty }
  var movedCount: Int { moves.reduce(0) { $0 + $1.videoIDs.count } }
}
