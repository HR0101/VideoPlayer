import Foundation
import Testing
@testable import VideoPlayer

/// オフライン中に変えた視聴位置・お気に入りを端末に貯め，つないだときに `/sync` へ送る（#132）。
@MainActor
@Suite(.serialized)
struct OfflineWatchStateSyncTests {
  /// `/sync` の代わり。GET はサーバーの文書を返し，PUT は受け取った文書をそのまま返す（失敗させることもできる）。
  private final class StubSync: URLProtocol {
    nonisolated(unsafe) static var serverDocument = Data("{}".utf8)
    nonisolated(unsafe) static var getStatus = 200
    nonisolated(unsafe) static var putStatus = 200
    nonisolated(unsafe) static var putBodies: [Data] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
      let url = request.url!
      var status = 404
      var body = Data()
      if url.path == "/sync" {
        if request.httpMethod == "PUT" {
          let sent = request.httpBody ?? Self.read(request.httpBodyStream)
          Self.putBodies.append(sent)
          status = Self.putStatus
          body = status == 200 ? sent : Data()
        } else {
          status = Self.getStatus
          body = status == 200 ? Self.serverDocument : Data()
        }
      }
      let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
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

  private let address = "http://watch-sync-test.local:8080"

  private func makeDefaults() -> UserDefaults {
    let name = "OfflineWatchStateSyncTests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
  }

  private func makeService(_ defaults: UserDefaults) -> PlaybackSyncService {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubSync.self]
    return PlaybackSyncService(defaults: defaults, session: URLSession(configuration: config), appliesToManagers: false)
  }

  private func resetServer(document: String = "{}") {
    StubSync.serverDocument = Data(document.utf8)
    StubSync.getStatus = 200
    StubSync.putStatus = 200
    StubSync.putBodies = []
  }

  /// PUT で送った文書の，お気に入りの状態。
  private func sentFavorite(_ id: String, in body: Data) throws -> Bool? {
    let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
    let favorites = json["favorites"] as? [String: [String: Any]]
    return favorites?[id]?["on"] as? Bool
  }

  @Test("オフライン中の変更は端末に残り，アプリを作り直しても「未送信あり」のまま")
  func offlineChangesSurviveRelaunch() {
    resetServer()
    let defaults = makeDefaults()
    let offline = makeService(defaults)
    #expect(!offline.hasPendingChanges)

    offline.setFavorite(videoID: "v1", isFavorite: true)
    offline.recordProgress(videoID: "v1", time: 42, force: true)

    #expect(StubSync.putBodies.isEmpty, "つないでいないので送らない")
    let relaunched = makeService(defaults)
    #expect(relaunched.hasPendingChanges)
    #expect(relaunched.favoriteState(videoID: "v1") == true)
    #expect(relaunched.resumeTime(videoID: "v1") == 42)
  }

  @Test("つなぐと，貯めた変更を送り，サーバーの新しい変更も取り込んで，未送信の印を消す")
  func connectSendsQueuedChanges() async throws {
    let serverNewer = Date().timeIntervalSince1970 * 1_000 + 60_000
    resetServer(document: #"{"favorites":{"x":{"on":true,"at":\#(serverNewer)}}}"#)
    let service = makeService(makeDefaults())
    service.setFavorite(videoID: "v1", isFavorite: true)

    await service.connect(serverAddress: address)

    let sent = try #require(StubSync.putBodies.last)
    #expect(try sentFavorite("v1", in: sent) == true, "オフライン中に付けたお気に入りを送る")
    #expect(service.favoriteState(videoID: "x") == true, "ほかの端末で付けたお気に入りを取り込む")
    #expect(!service.hasPendingChanges)
  }

  @Test("同じ項目は新しい方が残る（オフラインで後から外したものは，サーバーの古い「付ける」に戻らない）")
  func newerChangeWins() async throws {
    resetServer(document: #"{"favorites":{"v1":{"on":true,"at":1}}}"#)
    let service = makeService(makeDefaults())
    service.setFavorite(videoID: "v1", isFavorite: false)

    await service.connect(serverAddress: address)

    #expect(service.favoriteState(videoID: "v1") == false)
    #expect(try sentFavorite("v1", in: try #require(StubSync.putBodies.last)) == false)
  }

  @Test("送れなかったら未送信のまま残し，次に送れたときに消す")
  func failedPushStaysPending() async throws {
    resetServer()
    StubSync.putStatus = 500
    let service = makeService(makeDefaults())
    service.setFavorite(videoID: "v1", isFavorite: true)

    await service.connect(serverAddress: address)
    #expect(StubSync.putBodies.count == 1)
    #expect(service.hasPendingChanges, "送れなかった変更は残す")

    StubSync.putStatus = 200
    await service.sendPending()
    #expect(StubSync.putBodies.count == 2)
    #expect(try sentFavorite("v1", in: try #require(StubSync.putBodies.last)) == true)
    #expect(!service.hasPendingChanges)
  }

  @Test("未送信が無ければ，アプリに戻っても送らない")
  func nothingPendingSendsNothing() async {
    resetServer()
    let service = makeService(makeDefaults())
    await service.connect(serverAddress: address)
    StubSync.putBodies = []

    await service.sendPending()

    #expect(StubSync.putBodies.isEmpty)
  }
}
