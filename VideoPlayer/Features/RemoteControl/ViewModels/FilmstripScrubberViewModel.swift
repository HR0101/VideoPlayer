import Foundation
import UIKit

/// 全画面フィルムストリップの状態（HR0101/ArkServer#146）。
///
/// - なぞっている間は手元のプレビュー（`previewSeconds`）だけを動かし，Mac には送らない。
/// - 指を離したら（または VoiceOver の「この位置へ移動」で）1 回だけ Mac をシークする。
/// - シート画像は帯に見えている分だけ，2 枚ずつ取りに行く。
@MainActor
final class FilmstripScrubberViewModel: ObservableObject {
  enum LoadState: Equatable {
    case loading
    case ready
    /// 404．古い Mac か，この動画では作れない。
    case unavailable
    case failed(String)
  }

  @Published private(set) var loadState: LoadState = .loading
  @Published private(set) var manifest: FilmstripManifest?
  @Published private(set) var timeline: FilmstripTimeline?
  /// 手元で見ている時刻。
  @Published private(set) var previewSeconds: Double = 0
  /// 帯の幅いっぱいにあたる秒数（ピンチで変わる）。
  @Published private(set) var span: Double = 60
  /// 切り出したコマ（通し番号ごと）。
  @Published private(set) var tileImages: [Int: UIImage] = [:]
  /// Mac の再生位置についていくか。指で動かしたら止め，Mac へ送ったら戻す。
  @Published private(set) var followsMac = true

  private let serverAddress: String
  private let session: URLSession
  private var videoID: String?
  private var sheetImages: [Int: UIImage] = [:]
  private var pendingSheets: [Int] = []
  private var loadingSheets: Set<Int> = []
  private var failedSheets: Set<Int> = []
  private var loadTask: Task<Void, Never>?
  /// 目録を読み直すたびに進め，前の動画のシートを取り違えない。
  private var generation = 0
  private let maximumConcurrentSheetLoads = 2

  // なぞり・ピンチの始まりの値
  private var dragStartSeconds: Double?
  private var pinchStartSpan: Double?
  private var didPinchDuringGesture = false

  init(serverAddress: String, session: URLSession = .shared) {
    self.serverAddress = serverAddress
    self.session = session
  }

  var currentTileIndex: Int? {
    manifest?.tileIndex(forSeconds: previewSeconds)
  }

  /// 拡大して 1 コマが短くなっているときは 10 分の 1 秒まで出す。
  var showsTenths: Bool {
    guard let timeline else { return false }
    return timeline.clampSpan(span) <= 20
  }

  // MARK: - 読み込み

  func load(videoID: String, startAt seconds: Double) async {
    guard self.videoID != videoID || manifest == nil else { return }
    self.videoID = videoID
    generation += 1
    let current = generation
    loadState = .loading
    manifest = nil
    timeline = nil
    resetSheets()

    do {
      let manifest = try await FilmstripService.fetchManifest(
        videoID: videoID, serverAddress: serverAddress, session: session
      )
      guard current == generation else { return }
      let timeline = FilmstripTimeline(manifest: manifest)
      self.manifest = manifest
      self.timeline = timeline
      span = timeline.defaultSpan
      previewSeconds = timeline.clampTime(seconds)
      followsMac = true
      loadState = .ready
    } catch FilmstripServiceError.unavailable {
      guard current == generation else { return }
      loadState = .unavailable
    } catch {
      guard current == generation else { return }
      loadState = .failed(Self.message(for: error))
    }
  }

  func retry(startAt seconds: Double) async {
    guard let videoID else { return }
    manifest = nil
    self.videoID = nil
    await load(videoID: videoID, startAt: seconds)
  }

  /// 帯に見えているコマとプレビューのコマに要るシートを，プレビューのものを先にして取りに行く。
  func requestSheets(forTiles tileIndices: [Int]) {
    guard let manifest else { return }
    var wanted: [Int] = []
    if let preview = currentTileIndex {
      wanted.append(manifest.location(ofTile: preview).sheetIndex)
    }
    for index in tileIndices {
      let sheet = manifest.location(ofTile: index).sheetIndex
      if !wanted.contains(sheet) { wanted.append(sheet) }
    }
    let missing = wanted.filter {
      sheetImages[$0] == nil && !loadingSheets.contains($0) && !failedSheets.contains($0)
    }
    // 新しく見えたものを先頭にし，見えなくなった待ちは後ろへ回す。
    pendingSheets = missing + pendingSheets.filter { !missing.contains($0) }
    pumpSheetLoads()
  }

  private func pumpSheetLoads() {
    guard let manifest else { return }
    let current = generation
    while loadingSheets.count < maximumConcurrentSheetLoads, !pendingSheets.isEmpty {
      let index = pendingSheets.removeFirst()
      guard let sheet = manifest.sheet(at: index), sheetImages[index] == nil else { continue }
      loadingSheets.insert(index)
      Task { [weak self, serverAddress, session] in
        let image: UIImage?
        do {
          let data = try await FilmstripService.fetchSheet(sheet, serverAddress: serverAddress, session: session)
          image = UIImage(data: data)
        } catch {
          image = nil
        }
        self?.finishSheet(index, image: image, generation: current)
      }
    }
  }

  private func finishSheet(_ index: Int, image: UIImage?, generation finished: Int) {
    guard finished == generation else { return }
    loadingSheets.remove(index)
    if let image {
      sheetImages[index] = image
      cutTiles(fromSheet: index, image: image)
    } else {
      // 取れなかったシートは，この画面を開いている間は取り直さない（帯は空のまま見せる）。
      failedSheets.insert(index)
    }
    pumpSheetLoads()
  }

  /// シート 1 枚からコマを切り出しておく（なぞるたびに切り出さない）。
  private func cutTiles(fromSheet sheetIndex: Int, image: UIImage) {
    guard let manifest, let cgImage = image.cgImage else { return }
    let imageSize = CGSize(width: cgImage.width, height: cgImage.height)
    let first = sheetIndex * max(1, manifest.tilesPerSheet)
    let last = min(first + max(1, manifest.tilesPerSheet), manifest.tileCount)
    guard first < last else { return }
    var images = tileImages
    for tile in first..<last {
      let location = manifest.location(ofTile: tile)
      let rect = location.cropRect(inImageOfPixelSize: imageSize, manifestSheetSize: manifest.sheetPixelSize)
      if let cropped = cgImage.cropping(to: rect) {
        images[tile] = UIImage(cgImage: cropped)
      }
    }
    tileImages = images
  }

  private func resetSheets() {
    sheetImages = [:]
    tileImages = [:]
    pendingSheets = []
    loadingSheets = []
    failedSheets = []
  }

  // MARK: - Mac の再生位置についていく

  func macTimeChanged(_ seconds: Double) {
    guard followsMac, dragStartSeconds == nil, pinchStartSpan == nil, let timeline else { return }
    previewSeconds = timeline.clampTime(seconds)
  }

  func returnToMacPosition(_ seconds: Double) {
    followsMac = true
    macTimeChanged(seconds)
  }

  // MARK: - 指の操作

  /// なぞっている間。プレビューだけを動かす（Mac には送らない）。
  func dragChanged(translation: CGFloat, width: CGFloat) {
    guard let timeline else { return }
    if dragStartSeconds == nil {
      dragStartSeconds = previewSeconds
      followsMac = false
    }
    // ピンチ中は 2 本指の重心の動きで位置がずれないよう，位置は動かさない。
    guard pinchStartSpan == nil, !didPinchDuringGesture, let start = dragStartSeconds else { return }
    previewSeconds = timeline.seconds(draggingFrom: start, translation: translation, width: width, span: span)
  }

  /// 指を離した。シークすべき時刻を返す（ピンチだけだったときは nil）。
  /// ほとんど動かさずに離したときは，タップした所へ飛ぶ。
  func dragEnded(translation: CGFloat, location: CGFloat, width: CGFloat) -> Double? {
    defer {
      dragStartSeconds = nil
      if pinchStartSpan == nil { didPinchDuringGesture = false }
    }
    guard let timeline, !didPinchDuringGesture, pinchStartSpan == nil else { return nil }
    let tapThreshold: CGFloat = 6
    if abs(translation) < tapThreshold, let start = dragStartSeconds {
      previewSeconds = timeline.seconds(atX: location, width: width, center: start, span: span)
    }
    return previewSeconds
  }

  func pinchChanged(magnification: CGFloat) {
    guard let timeline else { return }
    if pinchStartSpan == nil {
      pinchStartSpan = span
      didPinchDuringGesture = true
    }
    span = timeline.zoomedSpan(from: pinchStartSpan ?? span, magnification: magnification)
  }

  func pinchEnded() {
    pinchStartSpan = nil
    // 指が全部離れていれば，次のなぞりは普通に扱う。
    if dragStartSeconds == nil { didPinchDuringGesture = false }
  }

  // MARK: - VoiceOver

  func adjustByAccessibilityStep(forward: Bool) {
    guard let timeline else { return }
    followsMac = false
    let step = timeline.accessibilityStep(span: span)
    previewSeconds = timeline.clampTime(previewSeconds + (forward ? step : -step))
  }

  func zoom(in zoomIn: Bool) {
    guard let timeline else { return }
    span = timeline.clampSpan(zoomIn ? span / 2 : span * 2)
  }

  /// Mac へ送ったあとは，また Mac の位置についていく。
  func didCommitSeek() {
    followsMac = true
  }

  private static func message(for error: Error) -> String {
    if let error = error as? LocalizedError, let description = error.errorDescription {
      return description
    }
    return "Macとの通信に失敗しました．同じWi-Fiに接続されているか確認してください．"
  }
}
