import Foundation
import MediaServerKit
import Testing
@testable import VideoPlayer

/// タグ・星・スマートアルバム（HR0101/ArkServer#121）。
/// 規則の評価とタグの正規化は Mac サーバーの `SmartAlbumEvaluator` と同じ結果になること，
/// `/sync` の文書は古い形も読め，項目ごとに新しい方を残してマージすることを確かめる。
@MainActor
struct TagsRatingsSmartAlbumTests {

  // MARK: - タグの正規化・星

  @Test("タグは前後の空白と先頭の # を落とし，大文字小文字を区別せずに重複を除く")
  func tagNormalization() {
    #expect(SmartAlbumEvaluator.normalizeTag("  #Live  Concert  ") == "Live Concert")
    #expect(SmartAlbumEvaluator.normalizeTag("###") == nil)
    #expect(SmartAlbumEvaluator.normalizeTag("   ") == nil)
    #expect(SmartAlbumEvaluator.normalizeTags(["#Rock", "rock", "Acoustic  Set", "  "]) == ["Rock", "Acoustic Set"])
  }

  @Test("星は 0〜5 に収める")
  func ratingClamp() {
    #expect(SmartAlbumEvaluator.clampRating(-3) == 0)
    #expect(SmartAlbumEvaluator.clampRating(4) == 4)
    #expect(SmartAlbumEvaluator.clampRating(99) == 5)
  }

  // MARK: - 規則の評価

  private func video(
    _ id: String,
    filename: String = "clip.mp4",
    duration: TimeInterval = 120,
    mediaType: String? = "video"
  ) -> RemoteVideoInfo {
    RemoteVideoInfo(id: id, filename: filename, duration: duration, importDate: Date(timeIntervalSince1970: 0), creationDate: nil, mediaType: mediaType)
  }

  @Test("すべて一致は全条件，いずれかに一致はどれか 1 つ")
  func matchModes() {
    let v = video("a")
    let all = SmartAlbumRule(name: "t", matchMode: .all, conditions: [.tagContains("stage"), .minRating(4)])
    let any = SmartAlbumRule(name: "t", matchMode: .any, conditions: [.tagContains("stage"), .minRating(4)])

    #expect(SmartAlbumEvaluator.matches(video: v, rule: all, tags: ["Stage"], rating: 4, isFavorite: false))
    #expect(!SmartAlbumEvaluator.matches(video: v, rule: all, tags: ["Stage"], rating: 3, isFavorite: false))
    #expect(SmartAlbumEvaluator.matches(video: v, rule: any, tags: ["Stage"], rating: 0, isFavorite: false))
    #expect(!SmartAlbumEvaluator.matches(video: v, rule: any, tags: [], rating: 3, isFavorite: false))
  }

  @Test("タグとファイル名は一部一致で，大文字小文字を区別しない")
  func partialMatches() {
    let v = video("a", filename: "Summer_LIVE_2024.mp4")
    let tagRule = SmartAlbumRule(name: "t", conditions: [.tagContains("#live")])
    let nameRule = SmartAlbumRule(name: "t", conditions: [.filenameContains(" live ")])
    #expect(SmartAlbumEvaluator.matches(video: v, rule: tagRule, tags: ["Live Concert"], rating: 0, isFavorite: false))
    #expect(!SmartAlbumEvaluator.matches(video: v, rule: tagRule, tags: ["Studio"], rating: 0, isFavorite: false))
    #expect(SmartAlbumEvaluator.matches(video: v, rule: nameRule, tags: [], rating: 0, isFavorite: false))
  }

  @Test("長さ・種類・お気に入り・星の上限で絞れる")
  func otherConditions() {
    let short = video("s", duration: 30)
    let photo = video("p", duration: 0, mediaType: "photo")
    let legacy = video("l", mediaType: nil)
    func match(_ v: RemoteVideoInfo, _ c: SmartAlbumCondition, rating: Int = 0, fav: Bool = false) -> Bool {
      SmartAlbumEvaluator.matches(video: v, rule: SmartAlbumRule(name: "t", conditions: [c]), tags: [], rating: rating, isFavorite: fav)
    }
    #expect(match(short, .maxDurationSeconds(60)))
    #expect(!match(short, .minDurationSeconds(60)))
    #expect(match(photo, .mediaType(.photo)))
    #expect(!match(photo, .mediaType(.video)))
    #expect(match(legacy, .mediaType(.video)), "種類を送らない古いサーバーの項目は動画とみなす")
    #expect(match(short, .isFavorite(true), fav: true))
    #expect(match(short, .isFavorite(false), fav: false))
    #expect(match(short, .maxRating(0), rating: 0), "★0以下 = 評価なしだけ")
    #expect(!match(short, .maxRating(0), rating: 1))
  }

  @Test("消した規則・条件の無い規則・空欄の条件には何も一致しない")
  func emptyOrDeletedRules() {
    let v = video("a")
    let deleted = SmartAlbumRule(name: "t", conditions: [.minRating(0)], isDeleted: true)
    let empty = SmartAlbumRule(name: "t", conditions: [])
    let blankTag = SmartAlbumRule(name: "t", conditions: [.tagContains("  # ")])
    #expect(!SmartAlbumEvaluator.matches(video: v, rule: deleted, tags: [], rating: 0, isFavorite: false))
    #expect(!SmartAlbumEvaluator.matches(video: v, rule: empty, tags: [], rating: 0, isFavorite: false))
    #expect(!SmartAlbumEvaluator.matches(video: v, rule: blankTag, tags: ["x"], rating: 0, isFavorite: false))
  }

  @Test("filter は ID ごとのタグ・星・お気に入りを引いて，並びを保ったまま絞る")
  func filterKeepsOrder() {
    let videos = [video("1"), video("2"), video("3")]
    let rule = SmartAlbumRule(name: "t", matchMode: .any, conditions: [.minRating(4), .isFavorite(true)])
    let result = SmartAlbumEvaluator.filter(
      videos: videos, rule: rule,
      tagsByVideoID: [:], ratingsByVideoID: ["3": 5, "2": 2], favoriteIDs: ["1"]
    )
    #expect(result.map(\.id) == ["1", "3"])
  }

  @Test("仮想アルバム ID とスマートアルバムの ID を行き来できる")
  func virtualAlbumID() {
    let rule = SmartAlbumRule(name: "t", conditions: [.minRating(1)])
    #expect(SmartAlbumRule.ruleID(fromVirtualAlbumID: rule.virtualAlbumID) == rule.id)
    #expect(SmartAlbumRule.ruleID(fromVirtualAlbumID: "FAVORITES") == nil)
    #expect(SmartAlbumRule.ruleID(fromVirtualAlbumID: "SMART:not-a-uuid") == nil)
  }

  @Test("編集中の内容は，空欄があると保存できず，保存するときは形をそろえる")
  func draftValidation() {
    var draft = SmartAlbumDraft()
    #expect(draft.validationMessage == "名前を入力してください")
    draft.name = "  ライブ  "
    #expect(draft.validationMessage == nil)
    draft.conditions = [.tagContains(" ")]
    #expect(draft.validationMessage == "空欄の条件があります")
    draft.conditions = []
    #expect(draft.validationMessage == "条件を1つ以上追加してください")

    draft.conditions = [.tagContains("  #Live  Set "), .minRating(9), .maxDurationSeconds(-5)]
    let id = UUID()
    let rule = draft.makeRule(id: id, updatedAt: 42)
    #expect(rule.id == id)
    #expect(rule.name == "ライブ")
    #expect(rule.conditions == [.tagContains("Live Set"), .minRating(5), .maxDurationSeconds(0)])
    #expect(rule.updatedAt == 42)
    #expect(!rule.isDeleted)
  }

  // MARK: - /sync の文書

  private func decode(_ json: String) throws -> PlaybackSyncDocument {
    try JSONDecoder().decode(PlaybackSyncDocument.self, from: Data(json.utf8))
  }

  @Test("tags / ratings / smartAlbums の無い古い文書も読める")
  func legacyDocumentDecodes() throws {
    let doc = try decode(#"{"schemaVersion":1,"favorites":{"v1":{"on":true,"at":5}}}"#)
    #expect(doc.tags.isEmpty)
    #expect(doc.ratings.isEmpty)
    #expect(doc.smartAlbums.isEmpty)
    #expect(doc.favorites["v1"]?.on == true)
  }

  @Test("Mac サーバーが書く形のタグ・星・スマートアルバムを読める")
  func serverDocumentDecodes() throws {
    let ruleID = UUID()
    let doc = try decode("""
    {
      "tags": {"V1": {"tags": ["#Stage", "stage", "4K"], "at": 10}},
      "ratings": {"V1": {"rating": 9, "at": 11}},
      "smartAlbums": {"\(ruleID.uuidString)": {
        "id": "\(ruleID.uuidString)", "name": "Top Live", "matchMode": "any",
        "conditions": [{"tagContains": {"_0": "Stage"}}, {"minRating": {"_0": 4}}, {"mediaType": {"_0": "photo"}}],
        "updatedAt": 12, "isDeleted": false
      }}
    }
    """)
    #expect(doc.tags["V1"]?.tags == ["Stage", "4K"], "読むときにも正規化する")
    #expect(doc.ratings["V1"]?.rating == 5, "読むときにも 0〜5 に収める")
    let rule = try #require(doc.smartAlbums[ruleID.uuidString])
    #expect(rule.name == "Top Live")
    #expect(rule.matchMode == .any)
    #expect(rule.conditions == [.tagContains("Stage"), .minRating(4), .mediaType(.photo)])
    #expect(rule.updatedAt == 12)
  }

  @Test("読めないスマートアルバムが 1 つあっても，ほかは読める")
  func unknownConditionIsSkipped() throws {
    let good = UUID().uuidString
    let bad = UUID().uuidString
    let doc = try decode("""
    {"smartAlbums": {
      "\(good)": {"id": "\(good)", "name": "ok", "conditions": [{"minRating": {"_0": 3}}], "updatedAt": 1},
      "\(bad)": {"id": "\(bad)", "name": "future", "conditions": [{"newKindFromFuture": {"_0": 1}}], "updatedAt": 1}
    },
    "favorites": {"v1": {"on": true, "at": 1}}}
    """)
    #expect(doc.smartAlbums.keys.sorted() == [good])
    #expect(doc.favorites["v1"]?.on == true)
  }

  @Test("書き出した文書を読み直すと同じ中身になる（端末に保存する形）")
  func roundTrip() throws {
    var doc = PlaybackSyncDocument()
    let rule = SmartAlbumRule(name: "r", matchMode: .all, conditions: [.isFavorite(true), .maxDurationSeconds(60)], updatedAt: 3)
    doc.tags["v1"] = PlaybackSyncTagEntry(tags: ["a"], at: 1)
    doc.ratings["v1"] = PlaybackSyncRatingEntry(rating: 4, at: 2)
    doc.smartAlbums[rule.id.uuidString] = rule
    let decoded = try JSONDecoder().decode(PlaybackSyncDocument.self, from: JSONEncoder().encode(doc))
    #expect(decoded.tags == doc.tags)
    #expect(decoded.ratings == doc.ratings)
    #expect(decoded.smartAlbums == doc.smartAlbums)
  }

  // MARK: - マージ

  @Test("タグ・星・スマートアルバムは項目ごとに at の新しい方を残し，片方にしか無い項目も残す")
  func mergeKeepsNewerPerItem() {
    let ruleID = UUID()
    var local = PlaybackSyncDocument()
    local.tags["v1"] = PlaybackSyncTagEntry(tags: ["local-new"], at: 20)
    local.tags["v2"] = PlaybackSyncTagEntry(tags: ["local-old"], at: 5)
    local.tags["onlyLocal"] = PlaybackSyncTagEntry(tags: ["x"], at: 1)
    local.ratings["v1"] = PlaybackSyncRatingEntry(rating: 1, at: 5)
    local.smartAlbums[ruleID.uuidString] = SmartAlbumRule(id: ruleID, name: "古い名前", conditions: [.minRating(1)], updatedAt: 5)

    var remote = PlaybackSyncDocument()
    remote.tags["v1"] = PlaybackSyncTagEntry(tags: ["remote-old"], at: 10)
    remote.tags["v2"] = PlaybackSyncTagEntry(tags: [], at: 10)
    remote.tags["onlyRemote"] = PlaybackSyncTagEntry(tags: ["y"], at: 1)
    remote.ratings["v1"] = PlaybackSyncRatingEntry(rating: 0, at: 10)
    remote.smartAlbums[ruleID.uuidString] = SmartAlbumRule(id: ruleID, name: "消した", conditions: [.minRating(1)], updatedAt: 9, isDeleted: true)

    let merged = PlaybackSyncService.merge(local, remote)
    #expect(merged.tags["v1"]?.tags == ["local-new"])
    #expect(merged.tags["v2"]?.tags == [], "ほかの端末で後から外したタグは外れたまま")
    #expect(merged.tags["onlyLocal"]?.tags == ["x"])
    #expect(merged.tags["onlyRemote"]?.tags == ["y"])
    #expect(merged.ratings["v1"]?.rating == 0, "後から「評価なし」にしたものが勝つ")
    #expect(merged.smartAlbums[ruleID.uuidString]?.isDeleted == true, "後から消したアルバムは戻らない")
  }

  @Test("同じ時刻なら端末側を残す（今までの項目と同じ）")
  func mergeTieKeepsLocal() {
    var local = PlaybackSyncDocument()
    local.ratings["v1"] = PlaybackSyncRatingEntry(rating: 3, at: 10)
    var remote = PlaybackSyncDocument()
    remote.ratings["v1"] = PlaybackSyncRatingEntry(rating: 5, at: 10)
    #expect(PlaybackSyncService.merge(local, remote).ratings["v1"]?.rating == 3)
  }

  // MARK: - 同期サービス越し

  /// `/sync` の代わり。GET はサーバーの文書を返し，PUT は受け取った文書をそのまま返す。
  private final class StubSync: URLProtocol {
    nonisolated(unsafe) static var serverDocument = Data("{}".utf8)
    nonisolated(unsafe) static var putBodies: [Data] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
      let url = request.url!
      var body = Data()
      if request.httpMethod == "PUT" {
        let sent = request.httpBody ?? Self.read(request.httpBodyStream)
        Self.putBodies.append(sent)
        body = sent
      } else {
        body = Self.serverDocument
      }
      let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: body)
      client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func read(_ stream: InputStream?) -> Data {
      guard let stream else { return Data() }
      stream.open()
      defer { stream.close() }
      var data = Data()
      var buffer = [UInt8](repeating: 0, count: 4096)
      while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count <= 0 { break }
        data.append(buffer, count: count)
      }
      return data
    }
  }

  private func makeService() -> PlaybackSyncService {
    let name = "TagsRatingsSmartAlbumTests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubSync.self]
    return PlaybackSyncService(defaults: defaults, session: URLSession(configuration: config), appliesToManagers: false)
  }

  @Test("つなぐと，端末で付けた星を送り，サーバーにしか無いタグも消さずに取り込む")
  func connectSendsWithoutDroppingServerValues() async throws {
    let ruleID = UUID()
    StubSync.serverDocument = Data("""
    {"tags": {"server-video": {"tags": ["from-mac"], "at": 1}},
     "smartAlbums": {"\(ruleID.uuidString)": {"id": "\(ruleID.uuidString)", "name": "Mac で作った", "conditions": [{"minRating": {"_0": 4}}], "updatedAt": 1}}}
    """.utf8)
    StubSync.putBodies = []
    let service = makeService()
    service.setRating(videoID: "phone-video", rating: 4)

    await service.connect(serverAddress: "http://tags-sync-test.local:8080")

    #expect(service.rating(videoID: "phone-video") == 4)
    #expect(service.tags(videoID: "server-video") == ["from-mac"])
    #expect(service.activeSmartAlbums.map(\.name) == ["Mac で作った"])

    let sent = try JSONDecoder().decode(PlaybackSyncDocument.self, from: try #require(StubSync.putBodies.last))
    #expect(sent.ratings["phone-video"]?.rating == 4)
    #expect(sent.tags["server-video"]?.tags == ["from-mac"], "サーバーの値をそのまま返し，消さない")
    #expect(sent.smartAlbums[ruleID.uuidString] != nil)
  }

  @Test("スマートアルバムを消すと，消した印を残す（一覧からは消える）")
  func deleteLeavesTombstone() {
    let service = makeService()
    let rule = SmartAlbumRule(name: "a", conditions: [.minRating(1)], updatedAt: 0)
    service.upsertSmartAlbum(rule)
    #expect(service.activeSmartAlbums.map(\.id) == [rule.id])

    service.deleteSmartAlbum(id: rule.id)
    #expect(service.activeSmartAlbums.isEmpty)
  }

  @Test("タグを全部外すと，画面用の一覧からは消える")
  func clearingTagsHidesEntry() {
    let service = makeService()
    service.setTags(videoID: "v1", tags: ["#a", "A", "b"])
    #expect(service.tags(videoID: "v1") == ["a", "b"])
    service.setTags(videoID: "v1", tags: [])
    #expect(service.tagsByVideoID["v1"] == nil)
    service.setRating(videoID: "v1", rating: 0)
    #expect(service.ratingsByVideoID["v1"] == nil)
  }
}
