import Foundation

/// アップロード・ダウンロードの 1 件。アプリを閉じても続くよう，ディスクにも残す。
struct TransferJob: Codable, Identifiable, Equatable, Sendable {
  /// ダウンロードしたものの置き場。
  enum Destination: String, Codable, Sendable {
    /// 写真アプリ
    case photos
    /// このアプリの中（オフラインのタブの「Macから保存」アルバム）。動画だけ
    case app
  }

  enum Kind: String, Codable, Sendable {
    /// iPhone → Mac（サーバーのアルバムへ足す）
    case upload
    /// Mac → iPhone（写真アプリへ保存する）
    case download
  }

  enum State: Codable, Equatable, Sendable {
    /// 順番待ち（同時に送る数を絞っているため）
    case waiting
    case running
    /// 写真アプリへ保存している（ダウンロードの最後）
    case saving
    case finished
    case failed(String)
    case cancelled

    var isActive: Bool {
      switch self {
      case .waiting, .running, .saving: return true
      case .finished, .failed, .cancelled: return false
      }
    }
  }

  let id: UUID
  let kind: Kind
  /// 画面に出す名前
  let filename: String
  let serverAddress: String
  /// アップロード先のアルバム
  var albumID: String?
  /// ダウンロードしたものを写真として保存するか（動画なら false）
  var isPhoto: Bool = false
  /// ダウンロード元
  var remoteURL: URL?
  /// ダウンロードしたものの置き場（前の版の一覧には無いので，無ければ写真アプリ）
  var destination: Destination?
  /// アップロードするファイル（アプリの中に移しておく。送り終えたら消す）
  var localFile: URL?
  /// 同じ操作でまとめて送ったもの（「全部終わったら」の判定に使う）
  var batchID: UUID?
  var state: State = .waiting
  var bytesDone: Int64 = 0
  /// 分かっていれば全体の大きさ
  var bytesTotal: Int64 = 0
  let createdAt: Date
  var finishedAt: Date?

  /// 0〜1。大きさが分からないうちは nil（画面では「準備中」）。
  var fraction: Double? {
    if state == .finished { return 1 }
    guard bytesTotal > 0 else { return nil }
    return min(1, Double(bytesDone) / Double(bytesTotal))
  }
}

/// 全体の進み具合（画面の下に出す 1 行）。
struct TransferSummary: Equatable, Sendable {
  var active = 0
  var finished = 0
  var failed = 0
  var bytesDone: Int64 = 0
  var bytesTotal: Int64 = 0
  var uploads = 0
  var downloads = 0
  /// いま送っている（または次に送る）1 件
  var current: TransferJob?

  init(jobs: [TransferJob]) {
    // 進み具合は，まだ動いているものと，それと同じ回にまとめて送ったものだけで数える（昔の完了分で 100% に寄らないように）。
    let activeBatches = Set(jobs.filter { $0.state.isActive }.compactMap(\.batchID))
    let relevant = jobs.filter { $0.state.isActive || ($0.batchID.map(activeBatches.contains) ?? false) }
    for job in relevant {
      switch job.state {
      case .waiting, .running, .saving: active += 1
      case .finished: finished += 1
      case .failed, .cancelled: break
      }
      if job.state != .cancelled {
        bytesTotal += job.bytesTotal
        bytesDone += job.state == .finished ? job.bytesTotal : job.bytesDone
      }
      if job.state.isActive {
        if job.kind == .upload { uploads += 1 } else { downloads += 1 }
      }
    }
    // 失敗は回に関わらず数える（やり直すかどうかを決めてもらうため）。
    failed = jobs.filter { if case .failed = $0.state { return true } else { return false } }.count
    current = relevant.first { $0.state == .running || $0.state == .saving } ?? relevant.first { $0.state == .waiting }
  }

  var isIdle: Bool { active == 0 }

  /// 全体の割合（大きさが分からなければ件数で）。
  var fraction: Double {
    if bytesTotal > 0 { return min(1, Double(bytesDone) / Double(bytesTotal)) }
    let total = active + finished
    return total == 0 ? 0 : Double(finished) / Double(total)
  }
}

/// 進み具合から残り時間を見積もる（直近の速さの平均）。
struct TransferRateEstimator: Sendable {
  private var samples: [(time: Date, bytes: Int64)] = []
  private let window: TimeInterval

  init(window: TimeInterval = 8) {
    self.window = window
  }

  mutating func record(bytes: Int64, at time: Date = Date()) {
    // 送り直しなどで減ったら，測り直す。
    if let last = samples.last, bytes < last.bytes { samples.removeAll() }
    samples.append((time, bytes))
    samples.removeAll { time.timeIntervalSince($0.time) > window }
  }

  /// 1 秒あたりのバイト数（測れなければ nil）。
  var bytesPerSecond: Double? {
    guard let first = samples.first, let last = samples.last else { return nil }
    let seconds = last.time.timeIntervalSince(first.time)
    guard seconds >= 1, last.bytes > first.bytes else { return nil }
    return Double(last.bytes - first.bytes) / seconds
  }

  /// 残りの秒数（測れなければ nil）。
  func remainingSeconds(remainingBytes: Int64) -> Double? {
    guard let rate = bytesPerSecond, rate > 0, remainingBytes > 0 else { return nil }
    return Double(remainingBytes) / rate
  }
}

/// 送り途中の一覧と，アップロードするファイルの置き場。
/// `Application Support/Transfers/` に置く（tmp は OS に消されることがあるため）。
struct TransferStore: Sendable {
  let rootURL: URL

  static var standard: TransferStore {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    return TransferStore(rootURL: base.appendingPathComponent("Transfers", isDirectory: true))
  }

  private var listURL: URL { rootURL.appendingPathComponent("jobs.json") }
  var filesURL: URL { rootURL.appendingPathComponent("files", isDirectory: true) }

  func load() -> [TransferJob] {
    guard let data = try? Data(contentsOf: listURL) else { return [] }
    return (try? JSONDecoder().decode([TransferJob].self, from: data)) ?? []
  }

  func save(_ jobs: [TransferJob]) {
    do {
      try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
      try JSONEncoder().encode(jobs).write(to: listURL, options: .atomic)
    } catch {
      // 一覧を残せなくても，送ること自体は続ける（次に開いたときに状態が分からなくなるだけ）。
    }
  }

  /// アップロードするファイルを，アプリの中の置き場へ移す（送り終えるまで消されないように）。
  func stage(_ source: URL, jobID: UUID) throws -> URL {
    let folder = filesURL.appendingPathComponent(jobID.uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let destination = folder.appendingPathComponent(source.lastPathComponent)
    try? FileManager.default.removeItem(at: destination)
    do {
      try FileManager.default.moveItem(at: source, to: destination)
    } catch {
      try FileManager.default.copyItem(at: source, to: destination)
    }
    return destination
  }

  func removeFiles(of jobID: UUID) {
    try? FileManager.default.removeItem(at: filesURL.appendingPathComponent(jobID.uuidString, isDirectory: true))
  }
}
