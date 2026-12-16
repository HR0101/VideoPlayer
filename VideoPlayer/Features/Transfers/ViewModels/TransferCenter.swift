import Foundation
import Photos
import UIKit
import UserNotifications

/// アップロード（iPhone → Mac）とダウンロード（Mac → 写真アプリ）をまとめて受け持つ。
///
/// - OS のバックグラウンドの送り受けを使うので，アプリを裏に回しても，OS に閉じられても続く。
///   終わったら OS がアプリを裏で起こし，結果を受け取って写真アプリへの保存などを済ませる。
/// - 送り途中の一覧をディスクに残すので，開き直しても進み具合と結果が分かる。
/// - 利用者がアプリをはらって終了すると，OS が送り受けを取り消す（iOS の決まり）。そのときは「中断」と出し，やり直せる。
@MainActor
final class TransferCenter: ObservableObject, TransferEngineDelegate {
  static let shared = TransferCenter()

  @Published private(set) var jobs: [TransferJob] = [] {
    didSet { refreshLiveActivity() }
  }
  /// アップロードが終わったアルバム（アルバム ID → 回数）。一覧を読み直すきっかけに使う。
  @Published private(set) var uploadRevisions: [String: Int] = [:]
  /// 全体の残り時間の見積もり（秒）。測れなければ nil。
  @Published private(set) var remainingSeconds: Double?
  /// Dynamic Island とロック画面の表示（テストでは使わない）。
  private let liveActivity: TransferLiveActivityController?

  private let store: TransferStore
  private let engine: TransferEngine
  private var estimator = TransferRateEstimator()
  /// まとめて送った回が全部終わったときに呼ぶもの（アプリを閉じると失われる。そのときは呼ばない）。
  private var batchCompletions: [UUID: ([TransferJob]) -> Void] = [:]
  private var saveTask: Task<Void, Never>?

  var summary: TransferSummary { TransferSummary(jobs: jobs) }

  init(store: TransferStore = .standard, engine: TransferEngine? = nil, showsLiveActivity: Bool = true) {
    self.store = store
    self.liveActivity = showsLiveActivity ? TransferLiveActivityController() : nil
    self.engine = engine ?? BackgroundTransferEngine(filesURL: store.filesURL)
    self.engine.delegate = self
    jobs = store.load()
    Task { await reconcileAfterLaunch() }
  }

  /// OS がアプリを裏で起こしたとき，届いた結果を受け取り終えるまで待つ。
  func handleBackgroundEvents() async {
    await (engine as? BackgroundTransferEngine)?.waitForBackgroundEvents()
  }

  // MARK: - 始める

  /// アップロードを積む。サーバーの上限を超えるものは，送らずに失敗として残す。
  /// - Parameter onFinished: この回が全部終わったら呼ぶ（成功したものだけを渡す）。
  func enqueueUploads(
    _ files: [(url: URL, filename: String)],
    serverAddress: String,
    albumID: String,
    onFinished: (([TransferJob]) -> Void)? = nil
  ) async {
    guard !files.isEmpty else { return }
    requestNotificationPermissionIfNeeded()
    let batchID = UUID()
    if let onFinished { batchCompletions[batchID] = onFinished }
    let limit = await ServerAPI.maxUploadBytes(serverAddress: serverAddress)

    for file in files {
      let id = UUID()
      var job = TransferJob(
        id: id, kind: .upload, filename: file.filename, serverAddress: serverAddress,
        albumID: albumID, batchID: batchID, createdAt: Date()
      )
      do {
        let staged = try store.stage(file.url, jobID: id)
        job.localFile = staged
        job.bytesTotal = Int64((try? staged.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
      } catch {
        job.state = .failed("ファイルを読み込めませんでした．")
        jobs.append(job)
        continue
      }
      if let limit, limit > 0, job.bytesTotal > Int64(limit) {
        job.state = .failed("Macが受け付ける大きさ（\(ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .file))）を超えています．")
        jobs.append(job)
        continue
      }
      jobs.append(job)
      start(job)
    }
    persist()
    finishBatchIfDone(batchID)
  }

  /// ダウンロードして，写真アプリか，このアプリの中へ保存する（同じ物を送っている途中なら重ねない）。
  /// 写真（画像）は，このアプリの中のライブラリが動画だけを扱うので，いつも写真アプリへ保存する。
  func startDownload(
    url: URL, serverAddress: String? = nil, filename: String, isPhoto: Bool,
    destination: TransferJob.Destination = .photos
  ) {
    guard !jobs.contains(where: { $0.kind == .download && $0.remoteURL == url && $0.state.isActive }) else { return }
    requestNotificationPermissionIfNeeded()
    let destination: TransferJob.Destination = isPhoto ? .photos : destination
    if destination == .photos { PHPhotoLibrary.requestAuthorization(for: .addOnly) { _ in } }
    var job = TransferJob(
      id: UUID(), kind: .download, filename: filename, serverAddress: serverAddress ?? "",
      isPhoto: isPhoto, remoteURL: url, createdAt: Date()
    )
    job.destination = destination
    jobs.append(job)
    start(job)
    persist()
  }

  private func start(_ job: TransferJob) {
    switch job.kind {
    case .upload:
      guard let file = job.localFile, let request = Self.uploadRequest(for: job) else {
        update(job.id) { $0.state = .failed("送り先が正しくありません．") }
        return
      }
      update(job.id) { $0.state = .running; $0.bytesDone = 0 }
      engine.startUpload(job, request: request, file: file)
    case .download:
      guard let url = job.remoteURL else { return }
      let request = job.serverAddress.isEmpty ? URLRequest(url: url) : ServerAuth.request(url, address: job.serverAddress)
      update(job.id) { $0.state = .running; $0.bytesDone = 0 }
      engine.startDownload(job, request: request)
    }
  }

  static func uploadRequest(for job: TransferJob) -> URLRequest? {
    guard let url = URL(string: "\(job.serverAddress)/upload"), let albumID = job.albumID else { return nil }
    var request = ServerAuth.request(url, address: job.serverAddress, method: "POST")
    request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
    let filename = job.filename.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "upload"
    request.setValue(filename, forHTTPHeaderField: "X-Filename")
    request.setValue(albumID, forHTTPHeaderField: "X-Album-Id")
    return request
  }

  // MARK: - 操作

  func cancel(_ id: UUID) {
    guard let job = jobs.first(where: { $0.id == id }), job.state.isActive else { return }
    engine.cancel(id)
    update(id) { $0.state = .cancelled; $0.finishedAt = Date() }
    cleanUpFiles(of: id, keepUploadSource: false)
    persist()
    if let batch = job.batchID { finishBatchIfDone(batch) }
  }

  func cancelAll() {
    for job in jobs where job.state.isActive { cancel(job.id) }
  }

  /// 失敗・中断したものを，もう一度送る。
  func retry(_ id: UUID) {
    guard let job = jobs.first(where: { $0.id == id }), !job.state.isActive, job.state != .finished else { return }
    if job.kind == .upload, job.localFile.map({ FileManager.default.fileExists(atPath: $0.path) }) != true {
      update(id) { $0.state = .failed("送るファイルが残っていません．もう一度選び直してください．") }
      persist()
      return
    }
    update(id) { $0.finishedAt = nil }
    start(jobs.first { $0.id == id }!)
    persist()
  }

  func retryAllFailed() {
    for job in jobs { if case .failed = job.state { retry(job.id) } }
  }

  /// 終わったもの・取り消したもの・失敗したものを一覧から消す。
  func clearFinished() {
    for job in jobs where !job.state.isActive { cleanUpFiles(of: job.id, keepUploadSource: false) }
    jobs.removeAll { !$0.state.isActive }
    persist()
  }

  // MARK: - TransferEngineDelegate

  func engine(progressFor jobID: UUID, bytesDone: Int64, bytesTotal: Int64) {
    update(jobID) { job in
      guard job.state.isActive else { return }
      job.state = .running
      job.bytesDone = bytesDone
      if bytesTotal > 0 { job.bytesTotal = bytesTotal }
    }
    let summary = self.summary
    estimator.record(bytes: summary.bytesDone)
    remainingSeconds = estimator.remainingSeconds(remainingBytes: summary.bytesTotal - summary.bytesDone)
    persistSoon()
  }

  func engine(uploadFinished jobID: UUID, statusCode: Int) {
    guard let job = jobs.first(where: { $0.id == jobID }), job.state != .cancelled else { return }
    if (200..<300).contains(statusCode) {
      update(jobID) { $0.state = .finished; $0.bytesDone = $0.bytesTotal; $0.finishedAt = Date() }
      cleanUpFiles(of: jobID, keepUploadSource: false)
      if let album = job.albumID { uploadRevisions[album, default: 0] += 1 }
      RemoteVideoListViewModel.invalidateAllMediaCache()
    } else {
      update(jobID) { $0.state = .failed(Self.describe(statusCode: statusCode)); $0.finishedAt = Date() }
    }
    persist()
    if let batch = job.batchID { finishBatchIfDone(batch) }
  }

  func engine(downloaded jobID: UUID, to file: URL, statusCode: Int) {
    guard let job = jobs.first(where: { $0.id == jobID }), job.state != .cancelled else {
      try? FileManager.default.removeItem(at: file)
      return
    }
    guard (200..<300).contains(statusCode) else {
      try? FileManager.default.removeItem(at: file)
      update(jobID) { $0.state = .failed(Self.describe(statusCode: statusCode)); $0.finishedAt = Date() }
      persist()
      return
    }
    update(jobID) { $0.state = .saving; $0.bytesDone = max($0.bytesDone, $0.bytesTotal) }
    if job.destination == .app {
      // このアプリの中（オフラインのタブの「Macから保存」アルバム）へ移す。
      do {
        _ = try LocalLibraryViewModel.importDownloadedVideo(at: file, filename: job.filename)
        update(jobID) { $0.state = .finished; $0.finishedAt = Date() }
      } catch {
        update(jobID) { $0.state = .failed("このアプリに保存できませんでした（\(error.localizedDescription)）．"); $0.finishedAt = Date() }
      }
      cleanUpFiles(of: jobID, keepUploadSource: false)
      persist()
      notifyIfAllDone()
      return
    }
    // 写真アプリが種類を見分けられるよう，元の拡張子を付けてから渡す。
    let named = file.deletingLastPathComponent().appendingPathComponent(job.filename)
    try? FileManager.default.removeItem(at: named)
    let source = (try? FileManager.default.moveItem(at: file, to: named)) != nil ? named : file
    saveToPhotoLibrary(source, isPhoto: job.isPhoto) { [weak self] error in
      guard let self else { return }
      if let error {
        self.update(jobID) { $0.state = .failed("写真アプリに保存できませんでした（\(error)）．"); $0.finishedAt = Date() }
      } else {
        self.update(jobID) { $0.state = .finished; $0.finishedAt = Date() }
      }
      self.cleanUpFiles(of: jobID, keepUploadSource: false)
      self.persist()
      self.notifyIfAllDone()
    }
  }

  func engine(failed jobID: UUID, message: String, cancelled: Bool) {
    guard let job = jobs.first(where: { $0.id == jobID }), job.state.isActive else { return }
    update(jobID) {
      $0.state = cancelled ? .cancelled : .failed(message)
      $0.finishedAt = Date()
    }
    persist()
    if let batch = job.batchID { finishBatchIfDone(batch) }
    notifyIfAllDone()
  }

  // MARK: - 開き直したとき

  /// 開き直したら，OS の中でまだ動いているものと突き合わせる。
  /// 一覧では動いていることになっているのに OS に無いもの（はらって終了したなど）は「中断」にする。
  /// （OS に閉じられている間に終わったものは，このあと delegate に結果が届いて「完了」に変わる。）
  private func reconcileAfterLaunch() async {
    guard jobs.contains(where: { $0.state.isActive }) else { return }
    let running = await engine.runningJobIDs()
    // 終わった分の知らせが先に届くよう，少し待ってから判断する。
    try? await Task.sleep(nanoseconds: 1_500_000_000)
    for job in jobs where job.state.isActive && job.state != .saving && !running.contains(job.id) {
      update(job.id) { $0.state = .failed("アプリが終了したため中断しました．"); $0.finishedAt = Date() }
    }
    persist()
  }

  // MARK: - 内部

  private func refreshLiveActivity() {
    liveActivity?.update(summary: summary, remainingSeconds: remainingSeconds)
  }

  private func update(_ id: UUID, _ change: (inout TransferJob) -> Void) {
    guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
    change(&jobs[index])
  }

  private func finishBatchIfDone(_ batchID: UUID) {
    let batch = jobs.filter { $0.batchID == batchID }
    guard !batch.isEmpty, !batch.contains(where: { $0.state.isActive }) else { return }
    notifyIfAllDone()
    guard let completion = batchCompletions.removeValue(forKey: batchID) else { return }
    completion(batch.filter { $0.state == .finished })
  }

  private func cleanUpFiles(of jobID: UUID, keepUploadSource: Bool) {
    guard !keepUploadSource else { return }
    store.removeFiles(of: jobID)
  }

  private func persist() {
    saveTask?.cancel()
    saveTask = nil
    store.save(jobs)
  }

  /// 進み具合は頻繁に来るので，書くのは 1 秒に 1 回にまとめる。
  private func persistSoon() {
    guard saveTask == nil else { return }
    saveTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 1_000_000_000)
      guard !Task.isCancelled, let self else { return }
      self.saveTask = nil
      self.store.save(self.jobs)
    }
  }

  private func saveToPhotoLibrary(_ file: URL, isPhoto: Bool, completion: @escaping @MainActor (String?) -> Void) {
    PHPhotoLibrary.shared().performChanges({
      if isPhoto {
        PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: file)
      } else {
        PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: file)
      }
    }) { success, error in
      let message = success ? nil : (error?.localizedDescription ?? "写真へのアクセスが許可されていません")
      Task { @MainActor in completion(message) }
    }
  }

  static func describe(statusCode: Int) -> String {
    switch statusCode {
    case 401: return "PINが必要です．サーバーにつなぎ直してから，やり直してください．"
    case 403: return "Macが受け付けませんでした（権限がありません）．"
    case 404: return "Macに見つかりませんでした．"
    case 413: return "Macが受け付ける大きさを超えています．"
    case 0: return "Macから応答がありませんでした．"
    default: return "Macが受け付けませんでした（\(statusCode)）．"
    }
  }

  // MARK: - 終わったことの知らせ（アプリが裏にいるとき）

  private var didRequestNotificationPermission = false

  private func requestNotificationPermissionIfNeeded() {
    guard !didRequestNotificationPermission else { return }
    didRequestNotificationPermission = true
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
  }

  /// 全部終わったら，アプリが裏にいるときだけ知らせる（表にいれば画面で分かる）。
  private func notifyIfAllDone() {
    guard !jobs.contains(where: { $0.state.isActive }),
          UIApplication.shared.applicationState != .active else { return }
    let recent = jobs.filter { ($0.finishedAt ?? .distantPast) > Date().addingTimeInterval(-6 * 60 * 60) }
    let done = recent.filter { $0.state == .finished }.count
    let failed = recent.filter { if case .failed = $0.state { return true } else { return false } }.count
    guard done + failed > 0 else { return }
    let content = UNMutableNotificationContent()
    content.title = failed == 0 ? "送り受けが終わりました" : "送り受けが終わりました（失敗 \(failed) 件）"
    content.body = failed == 0
      ? "\(done) 件を送り受けしました．"
      : "\(done) 件が終わり，\(failed) 件が失敗しました．アプリを開くとやり直せます．"
    UNUserNotificationCenter.current().add(
      UNNotificationRequest(identifier: "transfers-finished", content: content, trigger: nil)
    )
  }
}
