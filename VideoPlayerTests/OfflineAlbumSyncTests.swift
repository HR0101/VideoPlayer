import Foundation
import MediaServerKit
import Testing
@testable import VideoPlayer

/// サーバーのアルバムを端末に保存し，増減を合わせる（#132）。
@MainActor
@Suite(.serialized)
struct OfflineAlbumSyncTests {
  /// サーバーの代わり。パスごとに返す中身を決める。
  private final class StubServer: URLProtocol {
    nonisolated(unsafe) static var albumItems: [RemoteVideoInfo] = []
    nonisolated(unsafe) static var requestedPaths: [String] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
      let url = request.url!
      let path = url.path
      Self.requestedPaths.append(path)
      var status = 200
      var body = Data()
      if path.hasSuffix("/videos") {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        body = (try? encoder.encode(Self.albumItems)) ?? Data()
      } else if path.hasPrefix("/video/") {
        body = Data("media:\(url.lastPathComponent)".utf8)
      } else if path.hasPrefix("/thumbnail/") {
        body = Data("thumb:\(url.lastPathComponent)".utf8)
      } else {
        status = 404
      }
      let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: body)
      client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
  }

  private let address = "http://offline-test.local:8080"

  private func makeStore() -> (OfflineAlbumStore, URL) {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("OfflineAlbumSyncTests-\(UUID().uuidString)", isDirectory: true)
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubServer.self]
    StubServer.requestedPaths = []
    let store = OfflineAlbumStore(storage: OfflineAlbumStorage(rootURL: root), session: URLSession(configuration: config))
    return (store, root)
  }

  private func video(_ id: String, photo: Bool = false) -> RemoteVideoInfo {
    RemoteVideoInfo(
      id: id, filename: photo ? "\(id).HEIC" : "\(id).mov", duration: photo ? 0 : 30,
      importDate: Date(timeIntervalSince1970: 1_700_000_000), creationDate: nil, mediaType: photo ? "photo" : "video"
    )
  }

  private func savedItem(_ id: String) -> OfflineMediaItem {
    OfflineMediaItem(
      id: id, filename: "\(id).mp4", duration: 1, isPhoto: false, importDate: Date(),
      mediaFile: "\(id).mp4", thumbnailFile: nil, byteCount: 1
    )
  }

  @Test("取りに行くのはサーバーにあって端末に無いもの，消すのは端末にあってサーバーに無いもの")
  func planComparesServerAndSaved() {
    let plan = OfflineSyncPlan.make(
      saved: [savedItem("a"), savedItem("b")],
      server: [video("b"), video("c"), video("c")]
    )
    #expect(plan.toDownload.map(\.id) == ["c"], "同じ ID が 2 回来ても 1 回だけ取る")
    #expect(plan.toRemove.map(\.id) == ["a"])
    #expect(OfflineSyncPlan.make(saved: [savedItem("a")], server: [video("a")]).isEmpty)
  }

  @Test("保存するファイル名は，サーバーの値に何が来てもフォルダの外に出ない")
  func fileNamesStayInsideTheFolder() {
    let storage = OfflineAlbumStorage(rootURL: URL(fileURLWithPath: "/tmp/offline-root"))
    #expect(storage.folder(for: "../../etc").path.hasPrefix("/tmp/offline-root/"))
    #expect(!storage.folder(for: "../../etc").lastPathComponent.contains("/"))
    #expect(!OfflineAlbumStorage.mediaFileName(id: "../x", filename: "a.mov", isPhoto: false).contains("/"))
    #expect(OfflineAlbumStorage.mediaFileName(id: "v1", filename: "clip.MOV", isPhoto: false) == "v1.mov")
    #expect(OfflineAlbumStorage.mediaFileName(id: "v1", filename: "noext", isPhoto: true) == "v1.jpg")
    #expect(OfflineAlbumStorage.mediaFileName(id: "v1", filename: "a.toolongext", isPhoto: false) == "v1.mp4")
  }

  @Test("保存すると，メディアとサムネイルが端末に置かれ，作り直しても読み戻せる")
  func saveDownloadsEverything() async throws {
    let (store, root) = makeStore()
    defer { try? FileManager.default.removeItem(at: root) }
    StubServer.albumItems = [video("v1"), video("p1", photo: true)]

    let album = RemoteAlbumInfo(id: "album-1", name: "旅行", videoCount: 2, type: "video")
    store.save(album, serverAddress: address)
    await store.waitForSync("album-1")

    let saved = try #require(store.album("album-1"))
    #expect(saved.items.map(\.id) == ["v1", "p1"])
    #expect(saved.lastSyncedAt != nil)
    #expect(store.phases["album-1"] == nil)
    let media = store.storage.fileURL(albumID: "album-1", file: saved.items[0].mediaFile)
    #expect(try String(contentsOf: media, encoding: .utf8) == "media:v1")
    let thumb = try #require(saved.items[1].thumbnailFile)
    #expect(FileManager.default.fileExists(atPath: store.storage.fileURL(albumID: "album-1", file: thumb).path))
    #expect(saved.items[1].mediaFile == "p1.heic")

    let reloaded = OfflineAlbumStore(storage: store.storage, session: .shared)
    #expect(reloaded.album("album-1") == saved, "manifest から読み戻せる")
  }

  @Test("同期すると，サーバーで消えた分を端末から消し，増えた分だけを取る")
  func syncAddsAndRemoves() async throws {
    let (store, root) = makeStore()
    defer { try? FileManager.default.removeItem(at: root) }
    StubServer.albumItems = [video("a"), video("b")]
    store.save(RemoteAlbumInfo(id: "al", name: "A", videoCount: 2, type: "video"), serverAddress: address)
    await store.waitForSync("al")
    let removedFile = store.storage.fileURL(albumID: "al", file: try #require(store.album("al")).items[0].mediaFile)

    StubServer.albumItems = [video("c"), video("b")]
    StubServer.requestedPaths = []
    await store.sync(albumID: "al", serverAddress: address)

    #expect(store.album("al")?.items.map(\.id) == ["c", "b"], "サーバーの並びに合わせる")
    #expect(!FileManager.default.fileExists(atPath: removedFile.path), "サーバーで消えた a は端末からも消える")
    #expect(!StubServer.requestedPaths.contains("/video/b"), "保存済みの b は取り直さない")
    #expect(StubServer.requestedPaths.contains("/video/c"))
  }

  @Test("別のサーバーにつないでいるときは同期せず，理由を出す")
  func otherServerIsNotSynced() async {
    let (store, root) = makeStore()
    defer { try? FileManager.default.removeItem(at: root) }
    StubServer.albumItems = [video("a")]
    store.save(RemoteAlbumInfo(id: "al", name: "A", videoCount: 1, type: "video"), serverAddress: address)
    await store.waitForSync("al")
    StubServer.requestedPaths = []

    await store.sync(albumID: "al", serverAddress: "http://other.local:8080")

    #expect(StubServer.requestedPaths.isEmpty)
    #expect(store.phases["al"] == .failed(OfflineAlbumStore.SyncError.otherServer.localizedDescription))
    #expect(store.album("al")?.items.count == 1, "保存済みの分は消さない")
  }

  @Test("端末から外すと，フォルダごと消え，一覧からも消える")
  func removeDeletesTheFolder() async {
    let (store, root) = makeStore()
    defer { try? FileManager.default.removeItem(at: root) }
    StubServer.albumItems = [video("a")]
    store.save(RemoteAlbumInfo(id: "al", name: "A", videoCount: 1, type: "video"), serverAddress: address)
    await store.waitForSync("al")

    store.remove("al")

    #expect(!store.isSaved("al"))
    #expect(!FileManager.default.fileExists(atPath: store.storage.folder(for: "al").path))
  }
}
