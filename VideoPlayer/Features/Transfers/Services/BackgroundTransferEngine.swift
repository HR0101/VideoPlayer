import Foundation

/// 送り受けの実体からの知らせ（どれもメインスレッドで届く）。
@MainActor
protocol TransferEngineDelegate: AnyObject {
  func engine(progressFor jobID: UUID, bytesDone: Int64, bytesTotal: Int64)
  /// ダウンロードが届いた。`file` はアプリの中に移したもの。
  func engine(downloaded jobID: UUID, to file: URL, statusCode: Int)
  /// アップロードが終わった（成否は状態コードで判断する）。
  func engine(uploadFinished jobID: UUID, statusCode: Int)
  /// 通信に失敗した（取り消したときは `cancelled` が true）。
  func engine(failed jobID: UUID, message: String, cancelled: Bool)
}

/// 送り受けの実体。テストではネットワークを使わない代わりに差し替える。
@MainActor
protocol TransferEngine: AnyObject {
  var delegate: TransferEngineDelegate? { get set }
  func startUpload(_ job: TransferJob, request: URLRequest, file: URL)
  func startDownload(_ job: TransferJob, request: URLRequest)
  func cancel(_ jobID: UUID)
  /// いま実体の中で動いている（アプリを閉じる前から続いているものも含む）件の ID。
  func runningJobIDs() async -> Set<UUID>
}

/// iOS のバックグラウンドの送り受け（`URLSessionConfiguration.background`）。
///
/// アプリが裏に回っても，OS に閉じられても，送り受けは OS が続ける。終わると OS がアプリを裏で起こし，
/// `handleEventsForBackgroundURLSession` を経て，ここの delegate に結果が届く。
/// ただし，利用者がアプリの切り替え画面で上へはらって終了したときは，OS が送り受けを取り消す（iOS の決まり）。
final class BackgroundTransferEngine: NSObject, TransferEngine, URLSessionDataDelegate, URLSessionDownloadDelegate, @unchecked Sendable {
  static let sessionIdentifier = "com.HR.VideoPlayer.transfers"

  @MainActor weak var delegate: TransferEngineDelegate?
  private var session: URLSession!
  private let filesURL: URL
  /// OS が「裏で起こした分の知らせは全部渡した」と言ったら呼ぶもの。
  private let lock = NSLock()
  private var backgroundCompletion: (() -> Void)?
  /// 待ち始める前に「全部渡した」が来ていたら，待たずに終える。
  private var eventsFinishedEarly = false

  init(filesURL: URL) {
    self.filesURL = filesURL
    super.init()
    let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
    // 電源や回線の都合で待たされないように（同じ Wi-Fi の Mac へ送るので，通信量は気にしない）。
    config.isDiscretionary = false
    config.sessionSendsLaunchEvents = true
    config.allowsCellularAccess = true
    // Mac 側は届いた中身をまとめて受け取るので，同時に送るのは 2 件までにする。
    config.httpMaximumConnectionsPerHost = 2
    config.timeoutIntervalForResource = 6 * 60 * 60
    let queue = OperationQueue()
    queue.maxConcurrentOperationCount = 1
    session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
  }

  /// OS がアプリを裏で起こしたときの後始末（SwiftUI の `.backgroundTask(.urlSession)` から呼ぶ）。
  func waitForBackgroundEvents() async {
    await withCheckedContinuation { continuation in
      let finished = lock.withLock { () -> Bool in
        if eventsFinishedEarly {
          eventsFinishedEarly = false
          return true
        }
        backgroundCompletion = { continuation.resume() }
        return false
      }
      if finished { continuation.resume() }
    }
  }

  // MARK: TransferEngine

  @MainActor
  func startUpload(_ job: TransferJob, request: URLRequest, file: URL) {
    let task = session.uploadTask(with: request, fromFile: file)
    task.taskDescription = job.id.uuidString
    task.resume()
  }

  @MainActor
  func startDownload(_ job: TransferJob, request: URLRequest) {
    let task = session.downloadTask(with: request)
    task.taskDescription = job.id.uuidString
    task.resume()
  }

  @MainActor
  func cancel(_ jobID: UUID) {
    session.getAllTasks { tasks in
      tasks.first { $0.taskDescription == jobID.uuidString }?.cancel()
    }
  }

  @MainActor
  func runningJobIDs() async -> Set<UUID> {
    let tasks = await session.allTasks
    return Set(tasks.filter { $0.state == .running || $0.state == .suspended }
      .compactMap { $0.taskDescription.flatMap(UUID.init(uuidString:)) })
  }

  // MARK: URLSession delegate（delegate の専用キューで呼ばれる）

  private func jobID(of task: URLSessionTask) -> UUID? {
    task.taskDescription.flatMap(UUID.init(uuidString:))
  }

  private func deliver(_ body: @escaping @MainActor (TransferEngineDelegate) -> Void) {
    Task { @MainActor [weak self] in
      guard let delegate = self?.delegate else { return }
      body(delegate)
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                  totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
    guard let id = jobID(of: task) else { return }
    deliver { $0.engine(progressFor: id, bytesDone: totalBytesSent, bytesTotal: max(0, totalBytesExpectedToSend)) }
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                  totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
    guard let id = jobID(of: downloadTask) else { return }
    deliver { $0.engine(progressFor: id, bytesDone: totalBytesWritten, bytesTotal: max(0, totalBytesExpectedToWrite)) }
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
    guard let id = jobID(of: downloadTask) else { return }
    let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
    // この呼び出しが終わると OS が消すので，その場でアプリの中へ移す。
    let folder = filesURL.appendingPathComponent(id.uuidString, isDirectory: true)
    let destination = folder.appendingPathComponent("download")
    do {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try? FileManager.default.removeItem(at: destination)
      try FileManager.default.moveItem(at: location, to: destination)
      deliver { $0.engine(downloaded: id, to: destination, statusCode: status) }
    } catch {
      deliver { $0.engine(failed: id, message: "受け取ったファイルを置けませんでした．", cancelled: false) }
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    guard let id = jobID(of: task) else { return }
    if let error {
      let nsError = error as NSError
      let cancelled = nsError.code == NSURLErrorCancelled
      // OS が取り消した（アプリをはらって終了した）ときは，理由がここに入る。
      let reason = (nsError.userInfo[NSURLErrorBackgroundTaskCancelledReasonKey] as? Int)
        .map { $0 == NSURLErrorCancelledReasonUserForceQuitApplication }
      let message = reason == true
        ? "アプリを終了したため中断しました．"
        : Self.describe(nsError)
      deliver { $0.engine(failed: id, message: message, cancelled: cancelled && reason != true) }
      return
    }
    if task is URLSessionUploadTask {
      let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
      deliver { $0.engine(uploadFinished: id, statusCode: status) }
    }
  }

  func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
    let completion = lock.withLock { () -> (() -> Void)? in
      defer { backgroundCompletion = nil }
      if backgroundCompletion == nil { eventsFinishedEarly = true }
      return backgroundCompletion
    }
    DispatchQueue.main.async { completion?() }
  }

  static func describe(_ error: NSError) -> String {
    switch error.code {
    case NSURLErrorTimedOut: return "時間内に終わりませんでした．"
    case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorCannotConnectToHost,
         NSURLErrorCannotFindHost:
      return "Macにつながりませんでした．同じWi-Fiにあるか確かめてください．"
    default: return "通信に失敗しました（\(error.code)）．"
    }
  }
}
