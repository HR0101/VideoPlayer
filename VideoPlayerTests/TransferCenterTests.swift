import Foundation
import Testing
@testable import VideoPlayer

/// アップロード・ダウンロード：進み具合，終わったときの後始末，失敗とやり直し，開き直したとき。
@MainActor
@Suite(.serialized)
struct TransferCenterTests {
  /// 送り受けの実体の代わり。何を頼まれたかを記録し，結果はテストから渡す。
  private final class FakeEngine: TransferEngine {
    weak var delegate: TransferEngineDelegate?
    var uploads: [(job: TransferJob, request: URLRequest, file: URL)] = []
    var downloads: [TransferJob] = []
    var cancelled: [UUID] = []
    var running: Set<UUID> = []

    func startUpload(_ job: TransferJob, request: URLRequest, file: URL) { uploads.append((job, request, file)) }
    func startDownload(_ job: TransferJob, request: URLRequest) { downloads.append(job) }
    func cancel(_ jobID: UUID) { cancelled.append(jobID) }
    func runningJobIDs() async -> Set<UUID> { running }
  }

  /// つながらない宛先（上限の問い合わせがすぐ失敗する）。
  private let address = "http://127.0.0.1:1"

  private func makeStore() -> TransferStore {
    TransferStore(rootURL: FileManager.default.temporaryDirectory
      .appendingPathComponent("TransferCenterTests-\(UUID().uuidString)", isDirectory: true))
  }

  private func makeFile(_ name: String, bytes: Int = 1000) throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("picked-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent(name)
    try Data(repeating: 7, count: bytes).write(to: url)
    return url
  }

  @Test("アップロード：アプリの中へ移して送り，進み具合を出し，終わったらアルバムを読み直す合図と完了の知らせを出す")
  func uploadLifecycle() async throws {
    let store = makeStore(); defer { try? FileManager.default.removeItem(at: store.rootURL) }
    let engine = FakeEngine()
    let center = TransferCenter(store: store, engine: engine, showsLiveActivity: false)
    var finishedNames: [String]?

    await center.enqueueUploads(
      [(url: try makeFile("a.mov", bytes: 1000), filename: "a.mov"), (url: try makeFile("b.jpg", bytes: 3000), filename: "b.jpg")],
      serverAddress: address, albumID: "album-1"
    ) { finished in finishedNames = finished.map(\.filename) }

    #expect(engine.uploads.count == 2)
    let first = try #require(engine.uploads.first)
    #expect(first.request.httpMethod == "POST")
    #expect(first.request.url?.path == "/upload")
    #expect(first.request.value(forHTTPHeaderField: "X-Album-Id") == "album-1")
    #expect(first.request.value(forHTTPHeaderField: "X-Filename") == "a.mov")
    #expect(first.file.path.hasPrefix(store.filesURL.path), "tmp ではなくアプリの中へ移してから送る")
    #expect(center.summary.bytesTotal == 4000)

    center.engine(progressFor: first.job.id, bytesDone: 500, bytesTotal: 1000)
    #expect(center.summary.bytesDone == 500)
    #expect(abs(center.summary.fraction - 0.125) < 0.001)
    #expect(TransferText.title(center.summary) == "Macへ送っています（0/2）")

    center.engine(uploadFinished: first.job.id, statusCode: 200)
    #expect(center.jobs.first { $0.id == first.job.id }?.state == .finished)
    #expect(!FileManager.default.fileExists(atPath: first.file.path), "送り終えたファイルは消す")
    #expect(center.uploadRevisions["album-1"] == 1, "一覧を読み直す合図")
    #expect(finishedNames == nil, "まだ 1 件残っている")

    center.engine(uploadFinished: engine.uploads[1].job.id, statusCode: 200)
    #expect(finishedNames == ["a.mov", "b.jpg"], "全部終わったら，送れたものを渡す")
    #expect(center.summary.isIdle)
  }

  @Test("失敗したら理由を出し，やり直すと同じファイルをもう一度送る")
  func failureAndRetry() async throws {
    let store = makeStore(); defer { try? FileManager.default.removeItem(at: store.rootURL) }
    let engine = FakeEngine()
    let center = TransferCenter(store: store, engine: engine, showsLiveActivity: false)
    var finished: [String]?
    await center.enqueueUploads([(url: try makeFile("c.mov"), filename: "c.mov")], serverAddress: address, albumID: "al") {
      finished = $0.map(\.filename)
    }
    let job = try #require(engine.uploads.first?.job)

    center.engine(uploadFinished: job.id, statusCode: 401)
    #expect(center.jobs.first?.state == .failed(TransferCenter.describe(statusCode: 401)))
    #expect(center.summary.failed == 1)
    #expect(finished == [], "失敗したものは，元のファイルを消す対象にしない")
    #expect(FileManager.default.fileExists(atPath: try #require(center.jobs.first?.localFile).path), "やり直せるよう，ファイルは残す")

    center.retry(job.id)
    #expect(engine.uploads.count == 2)
    #expect(center.jobs.first?.state == .running)
  }

  @Test("取り消すと実体にも伝え，取り消し済みにする")
  func cancelling() async throws {
    let store = makeStore(); defer { try? FileManager.default.removeItem(at: store.rootURL) }
    let engine = FakeEngine()
    let center = TransferCenter(store: store, engine: engine, showsLiveActivity: false)
    await center.enqueueUploads([(url: try makeFile("d.mov"), filename: "d.mov")], serverAddress: address, albumID: "al")
    let job = try #require(center.jobs.first)

    center.cancel(job.id)

    #expect(engine.cancelled == [job.id])
    #expect(center.jobs.first?.state == .cancelled)
    // 取り消したあとに届いた「終わった」は反映しない。
    center.engine(uploadFinished: job.id, statusCode: 200)
    #expect(center.jobs.first?.state == .cancelled)
  }

  @Test("ダウンロード：Mac が断ったら失敗にする")
  func downloadRejected() throws {
    let store = makeStore(); defer { try? FileManager.default.removeItem(at: store.rootURL) }
    let engine = FakeEngine()
    let center = TransferCenter(store: store, engine: engine, showsLiveActivity: false)
    let url = try #require(URL(string: "\(address)/video/v1"))

    center.startDownload(url: url, serverAddress: address, filename: "v1.mp4", isPhoto: false)
    center.startDownload(url: url, serverAddress: address, filename: "v1.mp4", isPhoto: false)
    #expect(engine.downloads.count == 1, "同じものを重ねて落とさない")

    let file = try makeFile("download")
    center.engine(downloaded: engine.downloads[0].id, to: file, statusCode: 404)
    #expect(center.jobs.first?.state == .failed(TransferCenter.describe(statusCode: 404)))
    #expect(!FileManager.default.fileExists(atPath: file.path))
  }

  @Test("ダウンロード：「このアプリに保存」は，オフラインの「Macから保存」アルバムへ入れる（写真はいつも写真アプリ）")
  func downloadIntoTheApp() throws {
    let store = makeStore(); defer { try? FileManager.default.removeItem(at: store.rootURL) }
    let engine = FakeEngine()
    let center = TransferCenter(store: store, engine: engine, showsLiveActivity: false)
    let name = "dl-test-\(UUID().uuidString).mp4"
    let url = try #require(URL(string: "\(address)/video/\(name)"))

    center.startDownload(url: url, serverAddress: address, filename: name, isPhoto: false, destination: .app)
    let job = try #require(engine.downloads.first)
    #expect(job.destination == .app)

    let file = try makeFile("download", bytes: 64)
    center.engine(downloaded: job.id, to: file, statusCode: 200)

    let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    let saved = documents.appendingPathComponent("VideoAlbums/\(LocalLibraryViewModel.downloadsAlbumName)/\(name)")
    defer { try? FileManager.default.removeItem(at: saved) }
    #expect(FileManager.default.fileExists(atPath: saved.path))
    #expect(center.jobs.first?.state == .finished)
    #expect(TransferText.state(try #require(center.jobs.first)).contains("このアプリに保存しました"))

    let photo = try #require(URL(string: "\(address)/video/p1"))
    center.startDownload(url: photo, serverAddress: address, filename: "p1.jpg", isPhoto: true, destination: .app)
    #expect(engine.downloads.last?.destination == .photos, "写真はこのアプリのライブラリで見られないので，写真アプリへ")
  }

  @Test("開き直すと一覧を読み戻し，OS の中に無いものは「中断」にする")
  func relaunchMarksLostJobsAsInterrupted() async throws {
    let store = makeStore(); defer { try? FileManager.default.removeItem(at: store.rootURL) }
    let first = TransferCenter(store: store, engine: FakeEngine(), showsLiveActivity: false)
    await first.enqueueUploads(
      [(url: try makeFile("e.mov"), filename: "e.mov"), (url: try makeFile("f.mov"), filename: "f.mov")],
      serverAddress: address, albumID: "al"
    )
    let ids = first.jobs.map(\.id)

    let engine = FakeEngine()
    engine.running = [ids[1]]   // f.mov だけ OS の中でまだ続いている
    let relaunched = TransferCenter(store: store, engine: engine, showsLiveActivity: false)
    #expect(relaunched.jobs.map(\.id) == ids, "一覧はディスクから読み戻す")

    try await Task.sleep(nanoseconds: 2_000_000_000)
    #expect(relaunched.jobs[0].state == .failed("アプリが終了したため中断しました．"))
    #expect(relaunched.jobs[1].state == .running, "続いているものはそのまま")
  }

  @Test("全体の進み具合は，いま動いている回だけで数える")
  func summaryIgnoresOldBatches() {
    let old = TransferJob(id: UUID(), kind: .upload, filename: "old", serverAddress: "", batchID: UUID(),
                          state: .finished, bytesDone: 900, bytesTotal: 900, createdAt: Date())
    let batch = UUID()
    let done = TransferJob(id: UUID(), kind: .upload, filename: "done", serverAddress: "", batchID: batch,
                           state: .finished, bytesDone: 100, bytesTotal: 100, createdAt: Date())
    let running = TransferJob(id: UUID(), kind: .upload, filename: "run", serverAddress: "", batchID: batch,
                              state: .running, bytesDone: 50, bytesTotal: 100, createdAt: Date())
    let summary = TransferSummary(jobs: [old, done, running])
    #expect(summary.bytesTotal == 200)
    #expect(summary.bytesDone == 150)
    #expect(summary.active == 1 && summary.finished == 1)
    #expect(summary.current?.filename == "run")
  }

  @Test("Dynamic Island のバーは，今の割合に当たるよう始まりを過去にずらし，見積もった終わりへ向けて進む")
  func liveActivityStateLinesUpWithTheEstimate() {
    let now = Date(timeIntervalSince1970: 1_000)
    let running = TransferJob(id: UUID(), kind: .upload, filename: "a", serverAddress: "", batchID: UUID(),
                              state: .running, bytesDone: 250, bytesTotal: 1000, createdAt: now)
    let state = TransferLiveActivityController.makeState(summary: TransferSummary(jobs: [running]), remainingSeconds: 30, now: now)
    #expect(state.percentText == "25%")
    #expect(state.estimatedEnd == now.addingTimeInterval(30))
    // 残り 30 秒で 75% → 全体 40 秒 → 始まりは 10 秒前（25% に当たる）。
    #expect(abs((state.progressStart?.timeIntervalSince(now) ?? 0) + 10) < 0.001)
    #expect(state.isUpload)
    #expect(TransferLiveActivityController.makeState(summary: TransferSummary(jobs: [running]), remainingSeconds: nil, now: now).estimatedEnd == nil,
            "見積もれないときは，最後に分かった割合だけを出す")
  }

  @Test("残り時間は，直近の速さから見積もる")
  func remainingTimeEstimate() {
    var estimator = TransferRateEstimator(window: 10)
    let start = Date(timeIntervalSince1970: 0)
    estimator.record(bytes: 0, at: start)
    estimator.record(bytes: 1_000_000, at: start.addingTimeInterval(2))
    #expect(estimator.bytesPerSecond == 500_000)
    #expect(estimator.remainingSeconds(remainingBytes: 5_000_000) == 10)
    #expect(TransferText.duration(10) == "約10秒")
    #expect(TransferText.duration(150) == "約3分")
    #expect(TransferText.duration(3_900) == "約1時間5分")
  }
}
