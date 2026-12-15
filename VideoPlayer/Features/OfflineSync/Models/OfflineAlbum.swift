import Foundation
import MediaServerKit

/// 端末に丸ごと保存したサーバーのアルバム（#132）。
/// アルバムごとのフォルダに `manifest.json` として置き，中のメディアとサムネイルを同じフォルダに保存する。
struct OfflineAlbum: Codable, Identifiable, Equatable, Sendable {
  var id: String { albumID }
  /// サーバーのアルバム ID
  let albumID: String
  var name: String
  /// どのサーバーのアルバムか（`ServerAuth.key(for:)` の値）。別のサーバーにつないでいるときは同期しない。
  let serverKey: String
  var items: [OfflineMediaItem]
  var lastSyncedAt: Date?

  var totalBytes: Int64 { items.reduce(0) { $0 + $1.byteCount } }
}

/// 端末に保存したメディア 1 件。
struct OfflineMediaItem: Codable, Identifiable, Equatable, Sendable {
  /// サーバーのメディア ID
  let id: String
  let filename: String
  let duration: TimeInterval
  let isPhoto: Bool
  let importDate: Date
  /// アルバムのフォルダの中の，メディアのファイル名
  let mediaFile: String
  /// アルバムのフォルダの中の，サムネイルのファイル名（取れなかったときは nil）
  let thumbnailFile: String?
  let byteCount: Int64
}

/// サーバーの一覧と端末の保存分を比べて，取りに行くものと消すものを決める。
/// 保存済みのものは取り直さない（サーバーで中身が差し替わることは想定しない）。
struct OfflineSyncPlan: Equatable {
  let toDownload: [RemoteVideoInfo]
  let toRemove: [OfflineMediaItem]

  var isEmpty: Bool { toDownload.isEmpty && toRemove.isEmpty }

  static func make(saved: [OfflineMediaItem], server: [RemoteVideoInfo]) -> OfflineSyncPlan {
    let savedIDs = Set(saved.map(\.id))
    let serverIDs = Set(server.map(\.id))
    var seen = Set<String>()
    let download = server.filter { !savedIDs.contains($0.id) && seen.insert($0.id).inserted }
    let remove = saved.filter { !serverIDs.contains($0.id) }
    return OfflineSyncPlan(toDownload: download, toRemove: remove)
  }
}
