import Foundation
import MediaServerKit

/// サーバーのアルバムを端末に丸ごと保存し，つないだときに増減を合わせる（#132）。
///
/// - 保存: アルバムの一覧を取り，メディアとサムネイルを 1 件ずつ取りに行く。1 件ごとに manifest を書くので，
///   途中で止まっても（アプリを閉じても），次の同期で続きから取る。
/// - 同期: サーバーで増えた分を取り，消えた分を端末からも消す。つないでいるサーバーのアルバムだけが対象。
@MainActor
final class OfflineAlbumStore: ObservableObject {
  enum Phase: Equatable {
    case syncing(done: Int, total: Int)
    case failed(String)
  }

  enum SyncError: LocalizedError, Equatable {
    case otherServer
    case badResponse(Int)
    case notEnoughSpace(needed: Int64, available: Int64)

    var errorDescription: String? {
      switch self {
      case .otherServer:
        return "このアルバムを保存したサーバーにつないでいません．"
      case .badResponse(let status):
        return "サーバーから取得できませんでした（\(status)）．"
      case let .notEnoughSpace(needed, available):
        let formatter = ByteCountFormatter()
        return "端末の空き容量が足りません（必要 \(formatter.string(fromByteCount: needed))・空き \(formatter.string(fromByteCount: available))）．"
      }
    }
  }

  @Published private(set) var albums: [OfflineAlbum] = []
  /// 同期中・失敗したアルバムの状態（アルバム ID ごと）。何もしていないアルバムは載らない。
  @Published private(set) var phases: [String: Phase] = [:]

  let storage: OfflineAlbumStorage
  private let session: URLSession
  private var tasks: [String: Task<Void, Never>] = [:]
  /// 空き容量に残しておく余裕（ほかのアプリや OS のため）。
  private let reservedBytes: Int64 = 500 * 1024 * 1024

  init(storage: OfflineAlbumStorage = .standard, session: URLSession = .shared) {
    self.storage = storage
    self.session = session
    albums = storage.loadAll()
  }

  func isSaved(_ albumID: String) -> Bool { albums.contains { $0.albumID == albumID } }

  func album(_ albumID: String) -> OfflineAlbum? { albums.first { $0.albumID == albumID } }

  /// サーバーのアルバムを端末に保存する（保存の印を付け，同期を始める）。
  func save(_ remote: RemoteAlbumInfo, serverAddress: String) {
    if !isSaved(remote.id) {
      let album = OfflineAlbum(
        albumID: remote.id, name: remote.name, serverKey: ServerAuth.key(for: serverAddress),
        items: [], lastSyncedAt: nil
      )
      do {
        try storage.save(album)
      } catch {
        phases[remote.id] = .failed("保存の準備ができませんでした．\(error.localizedDescription)")
        return
      }
      albums = storage.loadAll()
    }
    startSync(albumID: remote.id, serverAddress: serverAddress)
  }

  /// 端末から外す（同期中なら止めてから，フォルダごと消す）。
  func remove(_ albumID: String) {
    tasks[albumID]?.cancel()
    tasks[albumID] = nil
    phases[albumID] = nil
    storage.removeAlbum(albumID)
    albums = storage.loadAll()
  }

  /// つないだサーバーのアルバムを，すべて同期する。
  func syncAll(serverAddress: String) {
    let key = ServerAuth.key(for: serverAddress)
    for album in albums where album.serverKey == key {
      startSync(albumID: album.albumID, serverAddress: serverAddress)
    }
  }

  /// 同期を始める（同じアルバムを同期中なら，重ねない）。
  func startSync(albumID: String, serverAddress: String) {
    guard tasks[albumID] == nil else { return }
    tasks[albumID] = Task { [weak self] in
      await self?.sync(albumID: albumID, serverAddress: serverAddress)
      self?.tasks[albumID] = nil
    }
  }

  /// 同期中なら，終わるまで待つ。
  func waitForSync(_ albumID: String) async {
    await tasks[albumID]?.value
  }

  /// 同期の本体。終わるまで待つ（テストと `startSync` から呼ぶ）。
  func sync(albumID: String, serverAddress: String) async {
    guard var album = album(albumID) else { return }
    do {
      guard album.serverKey == ServerAuth.key(for: serverAddress) else { throw SyncError.otherServer }
      phases[albumID] = .syncing(done: 0, total: 0)
      let serverItems = try await fetchItems(albumID: albumID, serverAddress: serverAddress)
      let plan = OfflineSyncPlan.make(saved: album.items, server: serverItems)

      // 消えた分を先に消す（空き容量を空けてから取りに行く）。
      if !plan.toRemove.isEmpty {
        let removed = Set(plan.toRemove.map(\.id))
        for item in plan.toRemove { storage.removeFiles(of: item, albumID: albumID) }
        album.items.removeAll { removed.contains($0.id) }
        try storage.save(album)
      }

      try checkSpace(for: plan.toDownload)
      let total = plan.toDownload.count
      for (index, remote) in plan.toDownload.enumerated() {
        try Task.checkCancellation()
        phases[albumID] = .syncing(done: index, total: total)
        let item = try await download(remote, albumID: albumID, serverAddress: serverAddress)
        // 取っている間に外されたら，manifest を書き直さない（消したフォルダを作り直さない）。
        guard !Task.isCancelled, isSaved(albumID) else {
          storage.removeFiles(of: item, albumID: albumID)
          throw CancellationError()
        }
        album.items.append(item)
        try storage.save(album)
        publish(album)
      }

      // サーバーの並び（新しい順など）に合わせる。
      let order = Dictionary(serverItems.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
      album.items.sort { (order[$0.id] ?? .max) < (order[$1.id] ?? .max) }
      album.lastSyncedAt = Date()
      try storage.save(album)
      publish(album)
      phases[albumID] = nil
    } catch is CancellationError {
      phases[albumID] = nil
    } catch {
      // 取り終えた分は manifest に残っているので，次の同期で続きから取る。
      publish(album)
      phases[albumID] = .failed(error.localizedDescription)
    }
  }

  // MARK: - 通信

  private func fetchItems(albumID: String, serverAddress: String) async throws -> [RemoteVideoInfo] {
    guard let url = URL(string: "\(serverAddress)/albums/\(albumID)/videos") else { throw URLError(.badURL) }
    var request = ServerAuth.request(url, address: serverAddress)
    request.cachePolicy = .reloadIgnoringLocalCacheData
    let (data, response) = try await session.data(for: request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard status == 200 else { throw SyncError.badResponse(status) }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode([RemoteVideoInfo].self, from: data)
  }

  /// メディア 1 件を取りに行き，フォルダへ置く。サムネイルは取れなくても続ける。
  private func download(_ remote: RemoteVideoInfo, albumID: String, serverAddress: String) async throws -> OfflineMediaItem {
    let folder = storage.folder(for: albumID)
    try storage.prepare(folder)

    guard let mediaURL = ServerAuth.mediaURL(address: serverAddress, path: "/video/\(remote.id)") else {
      throw URLError(.badURL)
    }
    let (temp, response) = try await session.download(for: ServerAuth.request(mediaURL, address: serverAddress))
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard status == 200 else {
      try? FileManager.default.removeItem(at: temp)
      throw SyncError.badResponse(status)
    }
    let mediaFile = OfflineAlbumStorage.mediaFileName(id: remote.id, filename: remote.filename, isPhoto: remote.isPhoto)
    let destination = folder.appendingPathComponent(mediaFile)
    try? FileManager.default.removeItem(at: destination)
    try FileManager.default.moveItem(at: temp, to: destination)
    let byteCount = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0

    var thumbnailFile: String?
    if let thumbURL = ServerAuth.mediaURL(address: serverAddress, path: "/thumbnail/\(remote.id)"),
       let (data, reply) = try? await session.data(for: ServerAuth.request(thumbURL, address: serverAddress)),
       (reply as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty {
      let name = OfflineAlbumStorage.thumbnailFileName(id: remote.id)
      if (try? data.write(to: folder.appendingPathComponent(name), options: .atomic)) != nil { thumbnailFile = name }
    }

    return OfflineMediaItem(
      id: remote.id, filename: remote.filename, duration: remote.duration, isPhoto: remote.isPhoto,
      importDate: remote.importDate, mediaFile: mediaFile, thumbnailFile: thumbnailFile, byteCount: byteCount
    )
  }

  /// 取りに行く分の大きさが分かれば，空き容量と比べる（旧サーバーは大きさを送らないので，そのときは比べない）。
  private func checkSpace(for items: [RemoteVideoInfo]) throws {
    let needed = items.reduce(Int64(0)) { $0 + ($1.fileSize ?? 0) }
    guard needed > 0, let available = storage.availableCapacity() else { return }
    if needed + reservedBytes > available {
      throw SyncError.notEnoughSpace(needed: needed, available: available)
    }
  }

  private func publish(_ album: OfflineAlbum) {
    if let index = albums.firstIndex(where: { $0.albumID == album.albumID }) {
      albums[index] = album
    }
  }
}
