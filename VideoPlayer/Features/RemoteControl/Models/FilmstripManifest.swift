import CoreGraphics
import Foundation

/// `GET /video/:id/scrubber` の目録（フィルムストリップ．HR0101/ArkServer#146）。
///
/// コマは 0 秒から `intervalSeconds` ごとに並び，`tilesPerSheet` 枚ずつ 1 枚のシート画像（JPEG）にまとめてある。
/// シートの中は左上から行ごとに並ぶ。計算はサーバーの `TactileScrubberSpriteManifest` と同じにしてある。
struct FilmstripManifest: Decodable, Equatable, Sendable {
  struct Sheet: Decodable, Equatable, Sendable {
    let index: Int
    /// シート画像のパス（`/video/<id>/scrubber/<index>`）。
    let url: String
    /// シート画像の ETag。手元に同じ ETag の画像があれば取りに行かなくてよい。
    let etag: String
    let startSeconds: Double
    let endSeconds: Double
    let tileCount: Int
  }

  let videoID: String
  let duration: Double
  let intervalSeconds: Double
  let columns: Int
  let rows: Int
  let tileWidth: Int
  let tileHeight: Int
  let tilesPerSheet: Int
  let tileCount: Int
  let sheetCount: Int
  let sheets: [Sheet]

  /// 応答をそのまま信じず，割り算や切り出しが壊れない値かを確かめる。
  var isUsable: Bool {
    columns > 0 && rows > 0 && tileWidth > 0 && tileHeight > 0
      && tilesPerSheet > 0 && tileCount > 0 && !sheets.isEmpty
      && intervalSeconds.isFinite && intervalSeconds > 0 && duration.isFinite && duration >= 0
  }

  /// サーバーと同じく，極端に短い間隔は 0.25 秒で止める。
  var interval: Double { max(intervalSeconds.isFinite ? intervalSeconds : 0, 0.25) }

  private var perSheet: Int { max(1, tilesPerSheet) }
  private var safeColumns: Int { max(1, columns) }

  /// 時刻 `seconds` を含むコマの通し番号（0 始まり）。範囲外は端のコマ。
  func tileIndex(forSeconds seconds: Double) -> Int {
    let clamped = min(max(seconds.isFinite ? seconds : 0, 0), max(duration, 0))
    let raw = Int((clamped / interval).rounded(.down))
    return min(max(0, raw), max(tileCount, 1) - 1)
  }

  /// コマの時刻（最後のコマは動画の長さで止まる）。
  func seconds(ofTile index: Int) -> Double {
    min(Double(max(index, 0)) * interval, max(duration, 0))
  }

  /// コマがどのシートのどこにあるか。
  func location(ofTile index: Int) -> FilmstripTileLocation {
    let flat = min(max(0, index), max(tileCount, 1) - 1)
    let sheetIndex = flat / perSheet
    let indexInSheet = flat % perSheet
    let column = indexInSheet % safeColumns
    let row = indexInSheet / safeColumns
    return FilmstripTileLocation(
      tileIndex: flat,
      sheetIndex: sheetIndex,
      column: column,
      row: row,
      cropRect: CGRect(x: column * tileWidth, y: row * tileHeight, width: tileWidth, height: tileHeight)
    )
  }

  func location(forSeconds seconds: Double) -> FilmstripTileLocation {
    location(ofTile: tileIndex(forSeconds: seconds))
  }

  func sheet(at index: Int) -> Sheet? {
    sheets.first { $0.index == index }
  }

  /// シート画像の格子の大きさ（ポイントではなく目録上のピクセル）。実際の画像が違う大きさなら比で直す。
  var sheetPixelSize: CGSize {
    CGSize(width: safeColumns * tileWidth, height: max(1, rows) * tileHeight)
  }
}

/// コマ 1 枚の置き場所。`cropRect` はシート画像の左上を原点にした目録上のピクセル。
struct FilmstripTileLocation: Equatable, Sendable {
  let tileIndex: Int
  let sheetIndex: Int
  let column: Int
  let row: Int
  let cropRect: CGRect

  /// 実際のシート画像の大きさに合わせて切り出し位置を直す（サーバーが縮めて返しても合うように）。
  func cropRect(inImageOfPixelSize imageSize: CGSize, manifestSheetSize: CGSize) -> CGRect {
    guard manifestSheetSize.width > 0, manifestSheetSize.height > 0 else { return cropRect }
    let sx = imageSize.width / manifestSheetSize.width
    let sy = imageSize.height / manifestSheetSize.height
    return CGRect(
      x: cropRect.minX * sx,
      y: cropRect.minY * sy,
      width: cropRect.width * sx,
      height: cropRect.height * sy
    ).integral
  }
}
