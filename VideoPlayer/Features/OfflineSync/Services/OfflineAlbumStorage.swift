import Foundation

/// 端末に保存したアルバムの置き場（#132）。
/// `Application Support/OfflineAlbums/<アルバム ID>/` に，`manifest.json` とメディア・サムネイルを置く。
/// 自分で取り込んだ動画（`Documents/VideoAlbums`）とは分けるので，同期で消しても，そちらには触れない。
/// サーバーから取り直せるので，iCloud のバックアップからは外す。
struct OfflineAlbumStorage: Sendable {
  let rootURL: URL

  static var standard: OfflineAlbumStorage {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    return OfflineAlbumStorage(rootURL: base.appendingPathComponent("OfflineAlbums", isDirectory: true))
  }

  private static let manifestName = "manifest.json"

  /// アルバムのフォルダ。ID はサーバーから来る値なので，`/` や `..` でフォルダの外に出ないよう，英数字以外を符号化する。
  func folder(for albumID: String) -> URL {
    let safe = albumID.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "album"
    return rootURL.appendingPathComponent(safe.isEmpty ? "album" : safe, isDirectory: true)
  }

  func fileURL(albumID: String, file: String) -> URL {
    folder(for: albumID).appendingPathComponent(file)
  }

  /// 保存するファイル名。メディア ID と，元のファイル名の拡張子から作る（どちらもフォルダの外に出ない形にする）。
  static func mediaFileName(id: String, filename: String, isPhoto: Bool) -> String {
    let safeID = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? UUID().uuidString
    let ext = (filename as NSString).pathExtension.lowercased()
    let safeExt = (1...5).contains(ext.count) && ext.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
      ? ext : (isPhoto ? "jpg" : "mp4")
    return "\(safeID).\(safeExt)"
  }

  static func thumbnailFileName(id: String) -> String {
    let safeID = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? UUID().uuidString
    return "\(safeID).thumb.jpg"
  }

  /// 保存したアルバムをすべて読む。読めない manifest は飛ばす。
  func loadAll() -> [OfflineAlbum] {
    let fm = FileManager.default
    guard let folders = try? fm.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) else {
      return []
    }
    // 日時は秒の小数まで残す既定の形で書く（読み戻しても同じ値になる）。
    let decoder = JSONDecoder()
    return folders.compactMap { folder in
      guard let data = try? Data(contentsOf: folder.appendingPathComponent(Self.manifestName)) else { return nil }
      return try? decoder.decode(OfflineAlbum.self, from: data)
    }
    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  /// manifest を書く。途中で落ちても前の manifest が壊れないよう，丸ごと置き換える。
  func save(_ album: OfflineAlbum) throws {
    let folder = folder(for: album.albumID)
    try prepare(folder)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    try encoder.encode(album).write(to: folder.appendingPathComponent(Self.manifestName), options: .atomic)
  }

  /// メディア 1 件のファイル（本体とサムネイル）を消す。
  func removeFiles(of item: OfflineMediaItem, albumID: String) {
    try? FileManager.default.removeItem(at: fileURL(albumID: albumID, file: item.mediaFile))
    if let thumb = item.thumbnailFile {
      try? FileManager.default.removeItem(at: fileURL(albumID: albumID, file: thumb))
    }
  }

  /// アルバムのフォルダごと消す。
  func removeAlbum(_ albumID: String) {
    try? FileManager.default.removeItem(at: folder(for: albumID))
  }

  /// フォルダを作り，置き場全体を iCloud のバックアップから外す。
  func prepare(_ folder: URL) throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var root = rootURL
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? root.setResourceValues(values)
  }

  /// 端末の空き容量（大事な用途として使える分）。取れないときは nil。
  func availableCapacity() -> Int64? {
    let url = FileManager.default.fileExists(atPath: rootURL.path) ? rootURL : rootURL.deletingLastPathComponent()
    let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
    return values?.volumeAvailableCapacityForImportantUsage
  }
}
