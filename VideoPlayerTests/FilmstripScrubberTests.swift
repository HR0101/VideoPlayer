import CoreGraphics
import Foundation
import Testing
@testable import VideoPlayer

/// 全画面フィルムストリップ：目録の読み取り・時刻とコマの位置・拡大縮小の計算・通信（HR0101/ArkServer#146）。
@MainActor
@Suite(.serialized)
struct FilmstripScrubberTests {
  // MARK: - 目録

  /// サーバーの `docs/api.md` にある 60 秒の動画の例と同じ形。
  private static let shortManifestJSON = """
    {
      "videoID": "v1", "duration": 60, "intervalSeconds": 2,
      "columns": 8, "rows": 4, "tileWidth": 160, "tileHeight": 90,
      "tilesPerSheet": 32, "tileCount": 31, "sheetCount": 1,
      "sheets": [
        { "index": 0, "url": "/video/v1/scrubber/0", "etag": "\\"sprite-aaa\\"",
          "startSeconds": 0, "endSeconds": 60, "tileCount": 31 }
      ]
    }
    """

  /// 1 時間の動画（間隔は 6 秒に広がり，601 コマ・19 枚）。
  private static var longManifestJSON: String {
    let sheets = (0..<19).map { index in
      """
      { "index": \(index), "url": "/video/v2/scrubber/\(index)", "etag": "\\"sprite-\(index)\\"",
        "startSeconds": \(index * 32 * 6), "endSeconds": \(min((index * 32 + 31) * 6, 3600)),
        "tileCount": \(index == 18 ? 601 - 18 * 32 : 32) }
      """
    }.joined(separator: ",")
    return """
      {
        "videoID": "v2", "duration": 3600, "intervalSeconds": 6,
        "columns": 8, "rows": 4, "tileWidth": 160, "tileHeight": 90,
        "tilesPerSheet": 32, "tileCount": 601, "sheetCount": 19,
        "sheets": [\(sheets)]
      }
      """
  }

  private func decode(_ json: String) throws -> FilmstripManifest {
    try JSONDecoder().decode(FilmstripManifest.self, from: Data(json.utf8))
  }

  @Test("目録の JSON をサーバーのキー名のまま読める")
  func decodesServerManifest() throws {
    let manifest = try decode(Self.shortManifestJSON)
    #expect(manifest.isUsable)
    #expect(manifest.duration == 60 && manifest.intervalSeconds == 2)
    #expect(manifest.columns == 8 && manifest.rows == 4)
    #expect(manifest.tileCount == 31 && manifest.sheetCount == 1)
    #expect(manifest.sheet(at: 0)?.url == "/video/v1/scrubber/0")
    #expect(manifest.sheet(at: 0)?.etag == "\"sprite-aaa\"")
    #expect(manifest.sheet(at: 1) == nil)
    #expect(manifest.sheetPixelSize == CGSize(width: 1280, height: 360))
  }

  @Test("割り算が壊れる目録は使わない")
  func rejectsBrokenManifest() throws {
    let broken = Self.shortManifestJSON.replacingOccurrences(of: "\"columns\": 8", with: "\"columns\": 0")
    #expect(try decode(broken).isUsable == false)
    let noSheets = """
      {"videoID":"v","duration":10,"intervalSeconds":2,"columns":8,"rows":4,"tileWidth":160,"tileHeight":90,
       "tilesPerSheet":32,"tileCount":6,"sheetCount":0,"sheets":[]}
      """
    #expect(try decode(noSheets).isUsable == false)
  }

  @Test("時刻 → コマの通し番号（範囲外は端のコマ）")
  func tileIndexForSeconds() throws {
    let manifest = try decode(Self.shortManifestJSON)
    #expect(manifest.tileIndex(forSeconds: 0) == 0)
    #expect(manifest.tileIndex(forSeconds: 1.99) == 0)
    #expect(manifest.tileIndex(forSeconds: 2) == 1)
    #expect(manifest.tileIndex(forSeconds: 59.9) == 29)
    #expect(manifest.tileIndex(forSeconds: 60) == 30)
    #expect(manifest.tileIndex(forSeconds: 1_000) == 30)
    #expect(manifest.tileIndex(forSeconds: -5) == 0)
    #expect(manifest.tileIndex(forSeconds: .nan) == 0)
    #expect(manifest.seconds(ofTile: 30) == 60)
    #expect(manifest.seconds(ofTile: 31) == 60)
  }

  @Test("コマのシート内の位置と切り出し範囲（サーバーの tileCoordinate と同じ）")
  func tileLocation() throws {
    let short = try decode(Self.shortManifestJSON)
    let ninth = short.location(ofTile: 9)
    #expect(ninth.sheetIndex == 0 && ninth.column == 1 && ninth.row == 1)
    #expect(ninth.cropRect == CGRect(x: 160, y: 90, width: 160, height: 90))

    let long = try decode(Self.longManifestJSON)
    #expect(long.interval == 6)
    let at1000 = long.location(forSeconds: 1_000)
    #expect(at1000.tileIndex == 166)
    #expect(at1000.sheetIndex == 5 && at1000.column == 6 && at1000.row == 0)
    #expect(at1000.cropRect == CGRect(x: 960, y: 0, width: 160, height: 90))
    let last = long.location(forSeconds: 3_600)
    #expect(last.tileIndex == 600 && last.sheetIndex == 18 && last.column == 0 && last.row == 3)
  }

  @Test("シート画像が縮んで返っても，比で切り出し位置を直す")
  func cropRectScalesWithImage() throws {
    let manifest = try decode(Self.shortManifestJSON)
    let rect = manifest.location(ofTile: 9).cropRect(
      inImageOfPixelSize: CGSize(width: 640, height: 180),
      manifestSheetSize: manifest.sheetPixelSize
    )
    #expect(rect == CGRect(x: 80, y: 45, width: 80, height: 45))
  }

  // MARK: - 時間軸

  private let minute = FilmstripTimeline(duration: 60, interval: 2, tileCount: 31)

  @Test("拡大・縮小の限度と，開いた直後の幅")
  func spanLimits() {
    #expect(minute.maximumSpan == 60)
    #expect(minute.minimumSpan == 8)
    #expect(minute.defaultSpan == 60)

    let hour = FilmstripTimeline(duration: 3_600, interval: 6, tileCount: 601)
    #expect(hour.maximumSpan == 3_600)
    #expect(hour.minimumSpan == 24)
    #expect(hour.defaultSpan == 300)

    let tiny = FilmstripTimeline(duration: 0, interval: 2, tileCount: 1)
    #expect(tiny.maximumSpan == 2 && tiny.minimumSpan == 2)
  }

  @Test("ピンチの倍率で幅が変わり，限度で止まる")
  func zoomedSpan() {
    #expect(minute.zoomedSpan(from: 60, magnification: 2) == 30)
    #expect(minute.zoomedSpan(from: 60, magnification: 100) == 8)
    #expect(minute.zoomedSpan(from: 60, magnification: 0.1) == 60)
    #expect(minute.zoomedSpan(from: 40, magnification: 0) == 40)
    #expect(minute.zoomedSpan(from: 40, magnification: .nan) == 40)
  }

  @Test("時間の窓は真ん中を軸にし，動画の端でははみ出す")
  func zoomedTimeWindow() {
    #expect(minute.window(center: 30, span: 20) == 20...40)
    #expect(minute.window(center: 0, span: 20) == -10...10)
    #expect(minute.window(center: 100, span: 20) == 50...70)
    // 幅は限度に収める
    #expect(minute.window(center: 30, span: 2) == 26...34)
  }

  @Test("なぞった量 → 時刻（左へなぞると先へ進む・端で止まる）")
  func dragToSeconds() {
    #expect(minute.seconds(draggingFrom: 30, translation: -100, width: 200, span: 20) == 40)
    #expect(minute.seconds(draggingFrom: 30, translation: 100, width: 200, span: 20) == 20)
    #expect(minute.seconds(draggingFrom: 30, translation: 1_000, width: 200, span: 20) == 0)
    #expect(minute.seconds(draggingFrom: 30, translation: -1_000, width: 200, span: 20) == 60)
    #expect(minute.seconds(draggingFrom: 30, translation: -100, width: 0, span: 20) == 30)
  }

  @Test("帯をタップした所の時刻")
  func tapToSeconds() {
    #expect(minute.seconds(atX: 50, width: 200, center: 30, span: 20) == 25)
    #expect(minute.seconds(atX: 100, width: 200, center: 30, span: 20) == 30)
    #expect(minute.seconds(atX: 0, width: 200, center: 0, span: 20) == 0)
  }

  @Test("VoiceOver の 1 段の幅は，拡大しているほど細かい")
  func accessibilityStep() {
    #expect(minute.accessibilityStep(span: 60) == 6)
    #expect(minute.accessibilityStep(span: 8) == 2)
  }

  @Test("帯に並べるコマ：間引かないとき")
  func visibleTilesWithoutThinning() {
    let tiles = minute.visibleTiles(center: 30, span: 20, width: 200, minimumTileWidth: 10)
    #expect(tiles.map(\.tileIndex) == Array(10...20))
    #expect(tiles.first == FilmstripVisibleTile(tileIndex: 10, x: 0, width: 20))
    #expect(tiles.last == FilmstripVisibleTile(tileIndex: 20, x: 200, width: 20))
  }

  @Test("帯に並べるコマ：細くなるときは間引き，番号を間引き幅の倍数にそろえる")
  func visibleTilesThinned() {
    let tiles = minute.visibleTiles(center: 30, span: 20, width: 200, minimumTileWidth: 50)
    #expect(tiles.map(\.tileIndex) == [9, 12, 15, 18])
    #expect(tiles.first == FilmstripVisibleTile(tileIndex: 9, x: -20, width: 60))
    // 少しなぞっても同じコマが並ぶ（ちらつかない）
    let nudged = minute.visibleTiles(center: 30.5, span: 20, width: 200, minimumTileWidth: 50)
    #expect(nudged.map(\.tileIndex) == [9, 12, 15, 18])
  }

  @Test("帯に並べるコマ：動画の終わりでは長さ 0 の最後のコマを出さない")
  func visibleTilesAtEnd() {
    let tiles = minute.visibleTiles(center: 60, span: 20, width: 200, minimumTileWidth: 10)
    #expect(tiles.map(\.tileIndex) == [25, 26, 27, 28, 29])
    #expect(tiles.last == FilmstripVisibleTile(tileIndex: 29, x: 80, width: 20))
  }

  @Test("帯に並べるコマ：長さ 0 の動画でも 1 コマは出す")
  func visibleTilesForEmptyVideo() {
    let tiny = FilmstripTimeline(duration: 0, interval: 2, tileCount: 1)
    let tiles = tiny.visibleTiles(center: 0, span: 2, width: 100, minimumTileWidth: 10)
    #expect(tiles == [FilmstripVisibleTile(tileIndex: 0, x: 50, width: 100)])
    #expect(minute.visibleTiles(center: 30, span: 20, width: 0, minimumTileWidth: 10).isEmpty)
  }

  @Test("時刻の表示と読み上げ")
  func timeFormat() {
    #expect(FilmstripTimeFormat.text(65) == "1:05")
    #expect(FilmstripTimeFormat.text(3_723) == "1:02:03")
    #expect(FilmstripTimeFormat.text(65.37, showsTenths: true) == "1:05.3")
    #expect(FilmstripTimeFormat.text(-3) == "0:00")
    #expect(FilmstripTimeFormat.spoken(3_723) == "1時間2分3秒")
    #expect(FilmstripTimeFormat.spoken(3_605) == "1時間0分5秒")
    #expect(FilmstripTimeFormat.spoken(65) == "1分5秒")
    #expect(FilmstripTimeFormat.spoken(5) == "5秒")
  }

  // MARK: - 通信

  private final class StubMac: URLProtocol {
    struct Reply {
      var status = 200
      var headers: [String: String] = [:]
      var body = Data()
    }

    struct Received {
      let path: String
      let ifNoneMatch: String?
      let pin: String?
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var replies: [String: [Reply]] = [:]
    nonisolated(unsafe) private static var received: [Received] = []

    static func reset() { lock.withLock { replies = [:]; received = [] } }
    static func enqueue(_ path: String, _ reply: Reply) {
      lock.withLock { replies[path, default: []].append(reply) }
    }
    static var requests: [Received] { lock.withLock { received } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
      let url = request.url!
      let reply: Reply = Self.lock.withLock {
        Self.received.append(Received(
          path: url.path,
          ifNoneMatch: request.value(forHTTPHeaderField: "If-None-Match"),
          pin: request.value(forHTTPHeaderField: "X-Auth-PIN")
        ))
        guard var queue = Self.replies[url.path], !queue.isEmpty else { return Reply(status: 404) }
        let next = queue.removeFirst()
        if queue.isEmpty { queue = [next] }
        Self.replies[url.path] = queue
        return next
      }
      let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: reply.body)
      client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
  }

  private let mac = "http://filmstrip-mac.local:8080"

  private func session() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubMac.self]
    return URLSession(configuration: config)
  }

  private func sheet(etag: String = "\"sprite-new\"") -> FilmstripManifest.Sheet {
    FilmstripManifest.Sheet(index: 0, url: "/video/v1/scrubber/0", etag: etag, startSeconds: 0, endSeconds: 60, tileCount: 31)
  }

  @Test("目録：200 は読み，404 は「使えない」，401 は PIN が要る")
  func manifestStatuses() async throws {
    StubMac.reset()
    StubMac.enqueue("/video/v1/scrubber", StubMac.Reply(body: Data(Self.shortManifestJSON.utf8)))
    let manifest = try await FilmstripService.fetchManifest(videoID: "v1", serverAddress: mac, session: session())
    #expect(manifest.tileCount == 31)

    await #expect(throws: FilmstripServiceError.unavailable) {
      _ = try await FilmstripService.fetchManifest(videoID: "old", serverAddress: mac, session: session())
    }

    StubMac.enqueue("/video/locked/scrubber", StubMac.Reply(status: 401))
    await #expect(throws: FilmstripServiceError.authenticationRequired) {
      _ = try await FilmstripService.fetchManifest(videoID: "locked", serverAddress: mac, session: session())
    }

    StubMac.enqueue("/video/junk/scrubber", StubMac.Reply(body: Data("{}".utf8)))
    await #expect(throws: FilmstripServiceError.invalidResponse) {
      _ = try await FilmstripService.fetchManifest(videoID: "junk", serverAddress: mac, session: session())
    }
  }

  @Test("シート：目録と同じ ETag が手元にあれば通信しない")
  func sheetCacheHitSkipsNetwork() async throws {
    StubMac.reset()
    let cache = FilmstripSheetCache()
    await cache.store(Data([1, 2, 3]), etag: "\"sprite-new\"", for: mac + "/video/v1/scrubber/0")
    let data = try await FilmstripService.fetchSheet(sheet(), serverAddress: mac, cache: cache, session: session())
    #expect(data == Data([1, 2, 3]))
    #expect(StubMac.requests.isEmpty)
  }

  @Test("シート：古い ETag は If-None-Match で確かめ，304 なら手元のものを使う")
  func sheetNotModified() async throws {
    StubMac.reset()
    let cache = FilmstripSheetCache()
    let key = mac + "/video/v1/scrubber/0"
    await cache.store(Data([9]), etag: "\"sprite-old\"", for: key)
    StubMac.enqueue("/video/v1/scrubber/0", StubMac.Reply(status: 304, headers: ["ETag": "\"sprite-new\""]))

    let data = try await FilmstripService.fetchSheet(sheet(), serverAddress: mac, cache: cache, session: session())
    #expect(data == Data([9]))
    #expect(StubMac.requests.map(\.ifNoneMatch) == ["\"sprite-old\""])
    #expect(await cache.entry(for: key)?.etag == "\"sprite-new\"")
  }

  @Test("シート：初めては If-None-Match なしで取り，ETag と一緒に覚える")
  func sheetFirstFetch() async throws {
    StubMac.reset()
    let cache = FilmstripSheetCache()
    StubMac.enqueue("/video/v1/scrubber/0", StubMac.Reply(headers: ["ETag": "\"sprite-new\""], body: Data([7, 7])))
    let data = try await FilmstripService.fetchSheet(sheet(), serverAddress: mac, cache: cache, session: session())
    #expect(data == Data([7, 7]))
    #expect(StubMac.requests.map(\.ifNoneMatch) == [nil])
    #expect(await cache.entry(for: mac + "/video/v1/scrubber/0")?.etag == "\"sprite-new\"")
  }

  @Test("シート：503 は Retry-After だけ待って取り直す")
  func sheetRetriesWhenBusy() async throws {
    StubMac.reset()
    let busy = StubMac.Reply(status: 503, headers: ["Retry-After": "1"])
    StubMac.enqueue("/video/v1/scrubber/0", busy)
    StubMac.enqueue("/video/v1/scrubber/0", busy)
    StubMac.enqueue("/video/v1/scrubber/0", StubMac.Reply(body: Data([5])))
    let waits = Recorder()
    let data = try await FilmstripService.fetchSheet(
      sheet(), serverAddress: mac, cache: FilmstripSheetCache(), session: session(),
      sleep: { await waits.append($0) }
    )
    #expect(data == Data([5]))
    #expect(await waits.values == [1, 1])
    #expect(StubMac.requests.count == 3)
  }

  @Test("シート：503 が続けば「混んでいる」であきらめる")
  func sheetGivesUpWhenAlwaysBusy() async throws {
    StubMac.reset()
    StubMac.enqueue("/video/v1/scrubber/0", StubMac.Reply(status: 503))
    await #expect(throws: FilmstripServiceError.busy) {
      _ = try await FilmstripService.fetchSheet(
        sheet(), serverAddress: mac, cache: FilmstripSheetCache(), session: session(),
        sleep: { _ in }
      )
    }
    #expect(StubMac.requests.count == FilmstripService.maximumBusyRetries + 1)
  }

  @Test("Retry-After の読み方")
  func retryAfterParsing() {
    #expect(FilmstripService.retryDelay(fromRetryAfter: nil) == 1)
    #expect(FilmstripService.retryDelay(fromRetryAfter: "1") == 1)
    #expect(FilmstripService.retryDelay(fromRetryAfter: " 2 ") == 2)
    #expect(FilmstripService.retryDelay(fromRetryAfter: "0") == 0.2)
    #expect(FilmstripService.retryDelay(fromRetryAfter: "30") == 5)
    #expect(FilmstripService.retryDelay(fromRetryAfter: "Wed, 21 Oct 2026 07:28:00 GMT") == 1)
  }

  @Test("手元の置き場は古いものから捨てる")
  func sheetCacheEvictsOldest() async {
    let cache = FilmstripSheetCache(capacity: 2)
    await cache.store(Data([1]), etag: "a", for: "1")
    await cache.store(Data([2]), etag: "b", for: "2")
    _ = await cache.entry(for: "1")  // 1 を使ったので 2 のほうが古くなる
    await cache.store(Data([3]), etag: "c", for: "3")
    #expect(await cache.entry(for: "1") != nil)
    #expect(await cache.entry(for: "2") == nil)
    #expect(await cache.entry(for: "3") != nil)
  }

  // MARK: - 指の操作（画面の状態）

  @Test("なぞる間はプレビューだけ動き，離すと送る時刻を返す・タップはその所へ・ピンチだけなら送らない")
  func gestureFlow() async throws {
    StubMac.reset()
    StubMac.enqueue("/video/v1/scrubber", StubMac.Reply(body: Data(Self.shortManifestJSON.utf8)))
    let model = FilmstripScrubberViewModel(serverAddress: mac, session: session())
    await model.load(videoID: "v1", startAt: 30)
    #expect(model.loadState == .ready)
    #expect(model.previewSeconds == 30 && model.span == 60 && model.followsMac)

    // 左へ 100pt なぞる（幅 200pt が 60 秒）→ 30 秒進む
    model.dragChanged(translation: 0, width: 200)
    model.dragChanged(translation: -100, width: 200)
    #expect(model.previewSeconds == 60)
    #expect(model.followsMac == false)
    // なぞっている間は Mac の位置についていかない
    model.macTimeChanged(5)
    #expect(model.previewSeconds == 60)
    #expect(model.dragEnded(translation: -100, location: 0, width: 200) == 60)

    // ほとんど動かさずに離した＝タップ：窓 30…90 の 4 分の 1 の所
    model.dragChanged(translation: 0, width: 200)
    #expect(model.dragEnded(translation: 2, location: 50, width: 200) == 45)

    // ピンチで 2 倍に拡大。ピンチ中のなぞりでは動かず，送らない
    model.dragChanged(translation: 0, width: 200)
    model.pinchChanged(magnification: 2)
    #expect(model.span == 30)
    model.dragChanged(translation: -50, width: 200)
    #expect(model.previewSeconds == 45)
    #expect(model.dragEnded(translation: -50, location: 0, width: 200) == nil)
    model.pinchEnded()

    // そのあとのなぞりは新しい幅で動く（幅 200pt が 30 秒）
    model.dragChanged(translation: 0, width: 200)
    model.dragChanged(translation: -20, width: 200)
    #expect(model.previewSeconds == 48)
    _ = model.dragEnded(translation: -20, location: 0, width: 200)

    // 送ったあとは Mac の位置にまたついていく
    model.macTimeChanged(10)
    #expect(model.previewSeconds == 48)
    model.didCommitSeek()
    model.macTimeChanged(10)
    #expect(model.previewSeconds == 10)
  }

  @Test("古い Mac（目録が 404）は「使えない」になる")
  func unavailableOnOldServer() async {
    StubMac.reset()
    let model = FilmstripScrubberViewModel(serverAddress: mac, session: session())
    await model.load(videoID: "v1", startAt: 0)
    #expect(model.loadState == .unavailable)
  }
}

private actor Recorder {
  private(set) var values: [TimeInterval] = []
  func append(_ value: TimeInterval) { values.append(value) }
}
