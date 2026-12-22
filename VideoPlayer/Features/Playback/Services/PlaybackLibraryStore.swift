import Foundation

struct PlaybackSyncProgressEntry: Codable {
  var t: Double
  var at: Double
}

struct PlaybackSyncMarkEntry: Codable {
  var on: Bool
  var at: Double
}

struct PlaybackSyncShortMarkEntry: Codable {
  var on: Bool
  var t: Double
  var at: Double
}

struct PlaybackSyncHistoryEntry: Codable {
  var id: String
  var at: Double
}

/// 動画ごとのタグ（HR0101/ArkServer#121）。外したときは空配列を新しい `at` で送る。
struct PlaybackSyncTagEntry: Codable, Equatable {
  var tags: [String]
  var at: Double

  init(tags: [String], at: Double) {
    self.tags = SmartAlbumEvaluator.normalizeTags(tags)
    self.at = at
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let rawTags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
    tags = SmartAlbumEvaluator.normalizeTags(rawTags)
    at = try container.decodeIfPresent(Double.self, forKey: .at) ?? 0
  }
}

/// 動画ごとの星（0〜5．0 は「評価なし」．HR0101/ArkServer#121）。
struct PlaybackSyncRatingEntry: Codable, Equatable {
  var rating: Int
  var at: Double

  init(rating: Int, at: Double) {
    self.rating = SmartAlbumEvaluator.clampRating(rating)
    self.at = at
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let rawRating = try container.decodeIfPresent(Int.self, forKey: .rating) ?? 0
    rating = SmartAlbumEvaluator.clampRating(rawRating)
    at = try container.decodeIfPresent(Double.self, forKey: .at) ?? 0
  }
}

/// 読めないスマートアルバム（新しい版で増えた条件など）が 1 つあっても，文書全体を読めなくしないための包み。
private struct LenientSmartAlbumRule: Decodable {
  let rule: SmartAlbumRule?

  init(from decoder: Decoder) throws {
    rule = try? SmartAlbumRule(from: decoder)
  }
}

/// `/sync` の文書。どの項目も省略でき，無い項目は空として読む（古いサーバー・古い端末の文書も読める）。
struct PlaybackSyncDocument: Codable {
  var schemaVersion = 1
  var updatedAt: Double = 0
  var progress: [String: PlaybackSyncProgressEntry] = [:]
  var favorites: [String: PlaybackSyncMarkEntry] = [:]
  var history: [PlaybackSyncHistoryEntry] = []
  var historyRemoved: [String: Double] = [:]
  var shortsFavs: [String: PlaybackSyncShortMarkEntry] = [:]
  /// 動画 ID ごとのタグ。
  var tags: [String: PlaybackSyncTagEntry] = [:]
  /// 動画 ID ごとの星。
  var ratings: [String: PlaybackSyncRatingEntry] = [:]
  /// スマートアルバム（キーは `rule.id.uuidString`）。消したものも `isDeleted` の印として残す。
  var smartAlbums: [String: SmartAlbumRule] = [:]

  init() {}

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
    updatedAt = try container.decodeIfPresent(Double.self, forKey: .updatedAt) ?? 0
    progress = try container.decodeIfPresent(
      [String: PlaybackSyncProgressEntry].self,
      forKey: .progress
    ) ?? [:]
    favorites = try container.decodeIfPresent(
      [String: PlaybackSyncMarkEntry].self,
      forKey: .favorites
    ) ?? [:]
    history = try container.decodeIfPresent(
      [PlaybackSyncHistoryEntry].self,
      forKey: .history
    ) ?? []
    historyRemoved = try container.decodeIfPresent(
      [String: Double].self,
      forKey: .historyRemoved
    ) ?? [:]
    shortsFavs = try container.decodeIfPresent(
      [String: PlaybackSyncShortMarkEntry].self,
      forKey: .shortsFavs
    ) ?? [:]
    tags = try container.decodeIfPresent(
      [String: PlaybackSyncTagEntry].self,
      forKey: .tags
    ) ?? [:]
    ratings = try container.decodeIfPresent(
      [String: PlaybackSyncRatingEntry].self,
      forKey: .ratings
    ) ?? [:]
    let lenientRules = (try? container.decodeIfPresent(
      [String: LenientSmartAlbumRule].self,
      forKey: .smartAlbums
    )) ?? nil
    smartAlbums = lenientRules?.compactMapValues(\.rule) ?? [:]
  }
}

/// Web・iOS・Androidで視聴状態を共有する同期サービスです．
/// 通信に失敗してもローカル保存は維持し，次回接続時にLWWで再マージします．
///
/// オフライン中（サーバーにつながっていない，または送れなかった）の変更は，文書ごと端末に残り，
/// 「未送信あり」の印を立てておく．つないだとき（`connect`）や，アプリに戻ったとき（`sendPending`）に送る（#132）。
/// サーバーは項目ごとに新しい方を残すので，オフライン中の変更と，ほかの端末の変更がぶつかっても失われない。
@MainActor
final class PlaybackSyncService: ObservableObject {
  static let shared = PlaybackSyncService()

  /// サーバーへまだ送れていない変更があるか（アプリを閉じても残る）。
  @Published private(set) var hasPendingChanges: Bool

  private let defaults: UserDefaults
  private let session: URLSession
  /// 同期した結果を，お気に入りなどの各マネージャーへ書き戻すか（テストでは書き戻さない）。
  private let appliesToManagers: Bool
  private let documentKey = "playback_sync_document_v1"
  private let pendingKey = "playback_sync_pending_v1"
  private let historyKey = "playback_history_ids"
  private let favoritesKey = "favorite_media_ids"
  private let shortsFavoritesKey = "shorts_favorite_clips"
  private let maxHistoryCount = 200
  private let progressUpdateInterval: Double = 4_000
  private let pushDelayNanoseconds: UInt64 = 1_500_000_000

  private var document: PlaybackSyncDocument
  private var serverAddress: String?
  private var pushTask: Task<Void, Never>?
  private var generation = 0

  init(defaults: UserDefaults = .standard, session: URLSession = .shared, appliesToManagers: Bool = true) {
    self.defaults = defaults
    self.session = session
    self.appliesToManagers = appliesToManagers
    hasPendingChanges = defaults.bool(forKey: pendingKey)
    if
      let data = defaults.data(forKey: documentKey),
      let decoded = try? JSONDecoder().decode(PlaybackSyncDocument.self, from: data)
    {
      document = decoded
    } else {
      document = Self.makeMigratedDocument(
        defaults: defaults,
        historyKey: historyKey,
        favoritesKey: favoritesKey,
        shortsFavoritesKey: shortsFavoritesKey
      )
      persistDocument()
    }
  }

  func connect(serverAddress: String) async {
    self.serverAddress = serverAddress
    pushTask?.cancel()

    guard let url = URL(string: "\(serverAddress)/sync") else { return }
    do {
      let (data, response) = try await session.data(
        for: ServerAuth.request(url, address: serverAddress)
      )
      guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return }
      let remote = try JSONDecoder().decode(PlaybackSyncDocument.self, from: data)
      document = Self.merge(document, remote, maxHistoryCount: maxHistoryCount)
      applyDocument()
      persistDocument()
      await pushNow()
    } catch {
      // LAN切断中はローカル状態を維持し，次回の接続で再同期します．
    }
  }

  /// まだ送れていない変更があれば，最後につないだサーバーへ送る（アプリに戻ったときに呼ぶ）。
  func sendPending() async {
    guard hasPendingChanges, serverAddress != nil else { return }
    pushTask?.cancel()
    await pushNow()
  }

  /// 同期文書の中のお気に入りの状態（記録が無ければ nil）。
  func favoriteState(videoID: String) -> Bool? {
    document.favorites[videoID]?.on
  }

  func resumeTime(videoID: String) -> Double? {
    guard let time = document.progress[videoID]?.t, time.isFinite, time > 1 else {
      return nil
    }
    return time
  }

  func recordProgress(videoID: String, time: Double, force: Bool = false) {
    guard time.isFinite, time >= 0 else { return }
    let now = Self.nowMilliseconds
    if !force, let previous = document.progress[videoID] {
      let elapsed = now - previous.at
      if elapsed < progressUpdateInterval || abs(previous.t - time) < 2 { return }
    }
    document.progress[videoID] = PlaybackSyncProgressEntry(t: time, at: now)
    markDirty()
  }

  func clearProgress(videoID: String) {
    document.progress[videoID] = PlaybackSyncProgressEntry(t: 0, at: Self.nowMilliseconds)
    markDirty()
  }

  func recordHistory(videoID: String) {
    let now = Self.nowMilliseconds
    document.history.removeAll { $0.id == videoID }
    document.history.insert(PlaybackSyncHistoryEntry(id: videoID, at: now), at: 0)
    if document.history.count > maxHistoryCount {
      document.history = Array(document.history.prefix(maxHistoryCount))
    }
    markDirty()
  }

  func removeHistory(videoID: String) {
    let now = Self.nowMilliseconds
    document.history.removeAll { $0.id == videoID }
    document.historyRemoved[videoID] = now
    markDirty()
  }

  func setFavorite(videoID: String, isFavorite: Bool) {
    document.favorites[videoID] = PlaybackSyncMarkEntry(
      on: isFavorite,
      at: Self.nowMilliseconds
    )
    markDirty()
  }

  func setShortFavorite(videoID: String, startTime: Double, isFavorite: Bool) {
    document.shortsFavs[videoID] = PlaybackSyncShortMarkEntry(
      on: isFavorite,
      t: startTime,
      at: Self.nowMilliseconds
    )
    markDirty()
  }

  // MARK: - タグ・星・スマートアルバム（HR0101/ArkServer#121）

  /// 動画に付いているタグ（無ければ空）。
  func tags(videoID: String) -> [String] {
    document.tags[videoID]?.tags ?? []
  }

  /// 動画の星（0 は「評価なし」）。
  func rating(videoID: String) -> Int {
    document.ratings[videoID]?.rating ?? 0
  }

  /// 消していないスマートアルバム（名前順）。
  var activeSmartAlbums: [SmartAlbumRule] {
    document.smartAlbums.values
      .filter { !$0.isDeleted }
      .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  /// 画面用に，タグと星が付いている動画だけを取り出したもの。
  var tagsByVideoID: [String: [String]] {
    document.tags.compactMapValues { $0.tags.isEmpty ? nil : $0.tags }
  }

  var ratingsByVideoID: [String: Int] {
    document.ratings.compactMapValues { $0.rating > 0 ? $0.rating : nil }
  }

  /// タグを付け直す。空配列は「すべて外した」として送る（サーバーの古いタグが戻らないように）。
  func setTags(videoID: String, tags: [String]) {
    document.tags[videoID] = PlaybackSyncTagEntry(tags: tags, at: Self.nowMilliseconds)
    markDirty()
  }

  /// 星を付ける。0 は「評価なし」として送る。
  func setRating(videoID: String, rating: Int) {
    document.ratings[videoID] = PlaybackSyncRatingEntry(rating: rating, at: Self.nowMilliseconds)
    markDirty()
  }

  /// スマートアルバムを作る・書き換える。時刻はここで付け直す。
  func upsertSmartAlbum(_ rule: SmartAlbumRule) {
    var stamped = rule
    stamped.updatedAt = Self.nowMilliseconds
    stamped.isDeleted = false
    document.smartAlbums[stamped.id.uuidString] = stamped
    markDirty()
  }

  /// スマートアルバムを消す。ほかの端末の古い定義で戻らないよう，消した印を残して送る。
  func deleteSmartAlbum(id: UUID) {
    let key = id.uuidString
    guard var existing = document.smartAlbums[key], !existing.isDeleted else { return }
    existing.isDeleted = true
    existing.updatedAt = Self.nowMilliseconds
    document.smartAlbums[key] = existing
    markDirty()
  }

  private func markDirty() {
    generation += 1
    setPending(true)
    persistDocument()
    guard serverAddress != nil else { return }
    pushTask?.cancel()
    pushTask = Task { @MainActor [weak self] in
      guard let self else { return }
      try? await Task.sleep(nanoseconds: pushDelayNanoseconds)
      guard !Task.isCancelled else { return }
      await pushNow()
    }
  }

  private func pushNow() async {
    guard let serverAddress, let url = URL(string: "\(serverAddress)/sync") else { return }
    let sentGeneration = generation
    do {
      var request = ServerAuth.request(url, address: serverAddress, method: "PUT")
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = try JSONEncoder().encode(document)
      let (data, response) = try await session.data(for: request)
      guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return }
      let remote = try JSONDecoder().decode(PlaybackSyncDocument.self, from: data)
      document = Self.merge(document, remote, maxHistoryCount: maxHistoryCount)
      applyDocument()
      persistDocument()
      if generation != sentGeneration {
        markDirty()
      } else {
        setPending(false)
      }
    } catch {
      // 次のローカル更新またはサーバー再接続時に再送します．
    }
  }

  /// 端末の文書とサーバーの文書を，項目ごとに `at` の新しい方を残してまとめる（同じ時刻なら端末側を残す）。
  nonisolated static func merge(
    _ local: PlaybackSyncDocument,
    _ remote: PlaybackSyncDocument,
    maxHistoryCount: Int = 200
  ) -> PlaybackSyncDocument {
    var result = local
    result.updatedAt = max(local.updatedAt, remote.updatedAt)

    for (id, entry) in remote.progress where entry.at > (result.progress[id]?.at ?? -1) {
      result.progress[id] = entry
    }
    for (id, entry) in remote.favorites where entry.at > (result.favorites[id]?.at ?? -1) {
      result.favorites[id] = entry
    }
    for (id, entry) in remote.shortsFavs where entry.at > (result.shortsFavs[id]?.at ?? -1) {
      result.shortsFavs[id] = entry
    }
    for (id, entry) in remote.tags where entry.at > (result.tags[id]?.at ?? -1) {
      result.tags[id] = entry
    }
    for (id, entry) in remote.ratings where entry.at > (result.ratings[id]?.at ?? -1) {
      result.ratings[id] = entry
    }
    for (id, rule) in remote.smartAlbums
      where rule.updatedAt > (result.smartAlbums[id]?.updatedAt ?? -1)
    {
      result.smartAlbums[id] = rule
    }
    for (id, removedAt) in remote.historyRemoved
      where removedAt > (result.historyRemoved[id] ?? -1)
    {
      result.historyRemoved[id] = removedAt
    }

    var newestHistory: [String: Double] = [:]
    for entry in local.history + remote.history where !entry.id.isEmpty {
      newestHistory[entry.id] = max(newestHistory[entry.id] ?? -1, entry.at)
    }
    result.history = newestHistory
      .filter { id, playedAt in playedAt > (result.historyRemoved[id] ?? -1) }
      .map { PlaybackSyncHistoryEntry(id: $0.key, at: $0.value) }
      .sorted { $0.at > $1.at }
    if result.history.count > maxHistoryCount {
      result.history = Array(result.history.prefix(maxHistoryCount))
    }
    return result
  }

  private func setPending(_ pending: Bool) {
    guard hasPendingChanges != pending else { return }
    hasPendingChanges = pending
    defaults.set(pending, forKey: pendingKey)
  }

  private func applyDocument() {
    guard appliesToManagers else { return }
    let historyIDs = document.history.map(\.id)
    let favoriteIDs = Set(
      document.favorites.compactMap { $0.value.on ? $0.key : nil }
    )
    let clips = document.shortsFavs.compactMap { videoID, entry -> ShortsFavoriteClip? in
      guard entry.on else { return nil }
      return ShortsFavoriteClip(
        id: UUID(),
        videoID: videoID,
        startTime: entry.t,
        endTime: entry.t + 15,
        addedAt: Date(timeIntervalSince1970: entry.at / 1_000)
      )
    }.sorted { $0.addedAt > $1.addedAt }

    PlaybackHistoryManager.shared.replaceFromSync(historyIDs)
    FavoritesManager.shared.replaceFromSync(favoriteIDs)
    ShortsFavoritesManager.shared.replaceFromSync(clips)
    MediaMetadataManager.shared.reloadFromSync()
  }

  private func persistDocument() {
    guard let data = try? JSONEncoder().encode(document) else { return }
    defaults.set(data, forKey: documentKey)
  }

  private static var nowMilliseconds: Double {
    Date().timeIntervalSince1970 * 1_000
  }

  private static func makeMigratedDocument(
    defaults: UserDefaults,
    historyKey: String,
    favoritesKey: String,
    shortsFavoritesKey: String
  ) -> PlaybackSyncDocument {
    var migrated = PlaybackSyncDocument()
    let history = defaults.stringArray(forKey: historyKey) ?? []
    migrated.history = history.enumerated().map { index, id in
      PlaybackSyncHistoryEntry(id: id, at: Double(history.count - index))
    }
    for id in defaults.stringArray(forKey: favoritesKey) ?? [] {
      migrated.favorites[id] = PlaybackSyncMarkEntry(on: true, at: 1)
    }
    if
      let data = defaults.data(forKey: shortsFavoritesKey),
      let clips = try? JSONDecoder().decode([ShortsFavoriteClip].self, from: data)
    {
      for clip in clips {
        migrated.shortsFavs[clip.videoID] = PlaybackSyncShortMarkEntry(
          on: true,
          t: clip.startTime,
          at: clip.addedAt.timeIntervalSince1970 * 1_000
        )
      }
    }
    return migrated
  }
}

@MainActor
final class PlaybackHistoryManager {
  static let shared = PlaybackHistoryManager()

  private let historyKey = "playback_history_ids"
  private let maxHistoryCount = 50

  func saveLastPlayed(id: String) {
    var ids = getHistoryIDs()
    ids.removeAll { $0 == id }
    ids.insert(id, at: 0)
    if ids.count > maxHistoryCount {
      ids = Array(ids.prefix(maxHistoryCount))
    }
    UserDefaults.standard.set(ids, forKey: historyKey)
    PlaybackSyncService.shared.recordHistory(videoID: id)
  }

  func getHistoryIDs() -> [String] {
    UserDefaults.standard.stringArray(forKey: historyKey) ?? []
  }

  func removeHistory(id: String) {
    var ids = getHistoryIDs()
    guard ids.contains(id) else { return }
    ids.removeAll { $0 == id }
    UserDefaults.standard.set(ids, forKey: historyKey)
    PlaybackSyncService.shared.removeHistory(videoID: id)
  }

  func getLastPlayedID() -> String? {
    getHistoryIDs().first
  }

  fileprivate func replaceFromSync(_ ids: [String]) {
    UserDefaults.standard.set(Array(ids.prefix(maxHistoryCount)), forKey: historyKey)
  }
}

@MainActor
final class FavoritesManager: ObservableObject {
  static let shared = FavoritesManager()

  private let key = "favorite_media_ids"
  @Published private(set) var ids: Set<String> = []

  private init() {
    ids = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
  }

  func isFavorite(_ id: String) -> Bool {
    ids.contains(id)
  }

  func toggle(_ id: String) {
    let isFavorite: Bool
    if ids.contains(id) {
      ids.remove(id)
      isFavorite = false
    } else {
      ids.insert(id)
      isFavorite = true
    }
    persist()
    PlaybackSyncService.shared.setFavorite(videoID: id, isFavorite: isFavorite)
  }

  func remove(_ id: String) {
    guard ids.remove(id) != nil else { return }
    persist()
    PlaybackSyncService.shared.setFavorite(videoID: id, isFavorite: false)
  }

  fileprivate func replaceFromSync(_ newIDs: Set<String>) {
    ids = newIDs
    persist()
  }

  private func persist() {
    UserDefaults.standard.set(Array(ids), forKey: key)
  }
}

struct ShortsFavoriteClip: Codable, Identifiable {
  let id: UUID
  let videoID: String
  let startTime: Double
  let endTime: Double
  let addedAt: Date
}

@MainActor
final class ShortsFavoritesManager: ObservableObject {
  static let shared = ShortsFavoritesManager()

  private let key = "shorts_favorite_clips"
  @Published private(set) var clips: [ShortsFavoriteClip] = []

  private init() {
    guard
      let data = UserDefaults.standard.data(forKey: key),
      let decoded = try? JSONDecoder().decode([ShortsFavoriteClip].self, from: data)
    else {
      return
    }
    clips = decoded
  }

  func addClip(videoID: String, startTime: Double, endTime: Double) {
    let clip = ShortsFavoriteClip(
      id: UUID(),
      videoID: videoID,
      startTime: startTime,
      endTime: endTime,
      addedAt: Date()
    )
    clips.insert(clip, at: 0)
    persist()
    PlaybackSyncService.shared.setShortFavorite(
      videoID: videoID,
      startTime: startTime,
      isFavorite: true
    )
  }

  func removeClip(id: UUID) {
    guard let clip = clips.first(where: { $0.id == id }) else { return }
    clips.removeAll { $0.id == id }
    persist()
    PlaybackSyncService.shared.setShortFavorite(
      videoID: clip.videoID,
      startTime: clip.startTime,
      isFavorite: false
    )
  }

  func isFavorite(videoID: String, startTime: Double) -> Bool {
    clips.contains {
      $0.videoID == videoID && abs($0.startTime - startTime) < 0.5
    }
  }

  func getClipId(videoID: String, startTime: Double) -> UUID? {
    clips.first {
      $0.videoID == videoID && abs($0.startTime - startTime) < 0.5
    }?.id
  }

  fileprivate func replaceFromSync(_ newClips: [ShortsFavoriteClip]) {
    clips = newClips
    persist()
  }

  private func persist() {
    guard let encoded = try? JSONEncoder().encode(clips) else { return }
    UserDefaults.standard.set(encoded, forKey: key)
  }
}
