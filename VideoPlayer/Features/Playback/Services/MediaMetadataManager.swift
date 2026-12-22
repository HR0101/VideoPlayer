import Foundation
import MediaServerKit

/// 動画のタグ・星・スマートアルバムを画面へ配る窓口（HR0101/ArkServer#121）。
///
/// 中身は `PlaybackSyncService` の `/sync` 文書にあり，Mac・ブラウザ・ほかの端末と共有される。
/// ここはその写しを `@Published` で持ち，書き換えは同期サービスへ流す（`FavoritesManager` と同じ形）。
@MainActor
final class MediaMetadataManager: ObservableObject {
  static let shared = MediaMetadataManager()

  @Published private(set) var tagsByVideoID: [String: [String]] = [:]
  @Published private(set) var ratingsByVideoID: [String: Int] = [:]
  @Published private(set) var smartAlbums: [SmartAlbumRule] = []

  private let sync: PlaybackSyncService

  private convenience init() {
    self.init(sync: PlaybackSyncService.shared)
  }

  /// テストでは，作った同期サービスを渡す。
  init(sync: PlaybackSyncService) {
    self.sync = sync
    reloadFromSync()
  }

  // MARK: - 読む

  func tags(for videoID: String) -> [String] {
    tagsByVideoID[videoID] ?? []
  }

  func rating(for videoID: String) -> Int {
    ratingsByVideoID[videoID] ?? 0
  }

  /// ライブラリで使われているタグすべて（重複を除き，名前順）。入力欄の候補に使う。
  var allTags: [String] {
    SmartAlbumEvaluator.normalizeTags(tagsByVideoID.values.flatMap { $0 })
      .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
  }

  func smartAlbum(id: UUID) -> SmartAlbumRule? {
    smartAlbums.first { $0.id == id }
  }

  /// 規則に合うメディアを，渡された並びのまま返す。
  func matchingVideos(for rule: SmartAlbumRule, in videos: [RemoteVideoInfo]) -> [RemoteVideoInfo] {
    SmartAlbumEvaluator.filter(
      videos: videos,
      rule: rule,
      tagsByVideoID: tagsByVideoID,
      ratingsByVideoID: ratingsByVideoID,
      favoriteIDs: FavoritesManager.shared.ids
    )
  }

  // MARK: - 書く

  func addTag(_ rawTag: String, to videoID: String) {
    guard let normalized = SmartAlbumEvaluator.normalizeTag(rawTag) else { return }
    let current = tags(for: videoID)
    guard !current.contains(where: { $0.localizedCaseInsensitiveCompare(normalized) == .orderedSame }) else { return }
    setTags(current + [normalized], for: videoID)
  }

  func removeTag(_ rawTag: String, from videoID: String) {
    guard let target = SmartAlbumEvaluator.normalizeTag(rawTag) else { return }
    let current = tags(for: videoID)
    let filtered = current.filter { $0.localizedCaseInsensitiveCompare(target) != .orderedSame }
    guard filtered.count != current.count else { return }
    setTags(filtered, for: videoID)
  }

  func setTags(_ rawTags: [String], for videoID: String) {
    sync.setTags(videoID: videoID, tags: rawTags)
    reloadFromSync()
  }

  /// 0 は「評価なし」。
  func setRating(_ rating: Int, for videoID: String) {
    sync.setRating(videoID: videoID, rating: rating)
    reloadFromSync()
  }

  func upsertSmartAlbum(_ rule: SmartAlbumRule) {
    sync.upsertSmartAlbum(rule)
    reloadFromSync()
  }

  func deleteSmartAlbum(id: UUID) {
    sync.deleteSmartAlbum(id: id)
    reloadFromSync()
  }

  /// 同期文書から写し直す（サーバーとマージしたあとにも呼ばれる）。
  func reloadFromSync() {
    let nextTags = sync.tagsByVideoID
    let nextRatings = sync.ratingsByVideoID
    let nextAlbums = sync.activeSmartAlbums
    if nextTags != tagsByVideoID { tagsByVideoID = nextTags }
    if nextRatings != ratingsByVideoID { ratingsByVideoID = nextRatings }
    if nextAlbums != smartAlbums { smartAlbums = nextAlbums }
  }
}
