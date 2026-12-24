import Foundation

/// 「Macで再生」の結果。失敗は理由ごとに分け，操作した画面で出し分ける（#10）。
enum MacPlaybackOutcome: Equatable {
  case opened
  /// ほかの送信の最中で，送らなかった（多重実行を防ぐ）
  case busy
  case failed(MacPlaybackFailure)
}

enum MacPlaybackFailure: Equatable {
  /// Mac につながらない（Wi-Fi・タイムアウトなど）
  case network
  /// PIN が要る・合わない（401）
  case authentication
  /// Mac 側が今は受け付けない（409。別の再生の最中など）
  case conflict(String)
  /// そのほか（応答が読めない・ほかのエラー）
  case other(String)

  init(_ error: Error) {
    switch error {
    case RemoteControlServiceError.authenticationRequired:
      self = .authentication
    case RemoteControlServiceError.serverRejected(409, let message):
      self = .conflict(message)
    case RemoteControlServiceError.serverRejected(_, let message):
      self = .other(message)
    case RemoteControlServiceError.invalidResponse, RemoteControlServiceError.invalidServerAddress:
      self = .other((error as? LocalizedError)?.errorDescription ?? "Macサーバーから正しい応答を受信できませんでした．")
    default:
      self = .network
    }
  }

  var title: String {
    switch self {
    case .network: return "Macにつながりませんでした"
    case .authentication: return "PINが必要です"
    case .conflict: return "Macが受け付けませんでした"
    case .other: return "Macで再生できませんでした"
    }
  }

  var message: String {
    switch self {
    case .network: return "iPhoneとMacが同じWi-Fiにあるか，Macのサーバーが動いているか確かめてください．"
    case .authentication: return "MacサーバーのPINを入力してから，もう一度お試しください．"
    case .conflict(let message), .other(let message): return message
    }
  }
}

@MainActor
final class RemoteControlViewModel: ObservableObject {
  @Published private(set) var playbackState = RemotePlaybackState.idle
  /// Mac で差分切り替え再生が動いていれば、こちらが `isAvailable` になる。
  /// 通常再生とは別のプレイヤーなので状態も別に持ち、リモコンの見た目を切り替える。
  @Published private(set) var variantState = RemoteVariantState.idle
  @Published private(set) var isLoading = false
  @Published private(set) var isSendingCommand = false
  @Published var errorMessage: String?

  private let session: URLSession
  private let pollingIntervalNanoseconds: UInt64
  private let openRefreshDelayNanoseconds: UInt64
  private var pollingTask: Task<Void, Never>?
  private var serverAddress: String?

  // MARK: 古い応答を捨てる（#7）
  //
  // 定期の状態取得と操作は同時に走るので，遅れて返った古い応答で新しい表示を巻き戻さないようにする。
  // - 送るたびに通し番号を振り，すでに画面へ出した番号より古い応答は捨てる。
  // - つなぐ先を替えたら（画面を離れたら）`epoch` を進め，前のつなぎ先の応答は捨てる。

  /// 要求ごとの通し番号。
  private var nextSequence = 0
  /// 画面へ出した応答のうち，いちばん新しい番号（通常再生・差分切り替え再生で別々に持つ）。
  private var appliedPlaybackSequence = 0
  private var appliedVariantSequence = 0
  /// つなぎ先を替えるたびに進める。
  private var epoch = 0

  private struct Ticket {
    let sequence: Int
    let epoch: Int
    let serverAddress: String
  }

  init(
    session: URLSession = .shared,
    pollingIntervalNanoseconds: UInt64 = 1_000_000_000,
    openRefreshDelayNanoseconds: UInt64 = 350_000_000
  ) {
    self.session = session
    self.pollingIntervalNanoseconds = pollingIntervalNanoseconds
    self.openRefreshDelayNanoseconds = openRefreshDelayNanoseconds
  }

  func start(serverAddress: String?) {
    guard self.serverAddress != serverAddress || pollingTask == nil else { return }
    stop()
    switchServer(to: serverAddress)
    guard serverAddress != nil else {
      playbackState = .idle
      variantState = .idle
      errorMessage = nil
      return
    }

    pollingTask = Task { [weak self] in
      guard let self else { return }
      await self.refresh(showLoading: true)
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: self.pollingIntervalNanoseconds)
        guard !Task.isCancelled else { return }
        await self.refresh(showLoading: false)
      }
    }
  }

  /// 定期の取得を止める。返ってくる途中の応答も捨てる。
  func stop() {
    pollingTask?.cancel()
    pollingTask = nil
    epoch += 1
  }

  func refresh(showLoading: Bool = false) async {
    // 操作を送っている間は取りに行かない。後から出した取得が操作より先に処理されると，
    // 操作前の状態が「新しい番号」で画面に出て，操作の応答のほうが捨てられてしまうため。
    if isSendingCommand && !showLoading { return }
    guard let ticket = makeTicket() else {
      playbackState = .idle
      variantState = .idle
      return
    }
    if showLoading { isLoading = true }
    defer { if showLoading { isLoading = false } }

    // 通常再生と差分切り替え再生は別のプレイヤーなので、1 回の更新で両方を見に行く。
    // 順番待ちさせると更新が 2 倍もたつくため、並べて投げて両方そろってから反映する。
    // 片方が失敗しても，取れたほうは反映する（差分側の失敗で，通常再生まで操作できなくしない）。
    async let playback = fetchPlaybackResult(ticket: ticket)
    async let variant = fetchVariantResult(ticket: ticket)
    let (playbackResult, variantResult) = await (playback, variant)
    guard !Task.isCancelled else { return }

    var firstError: Error?
    switch playbackResult {
    case .success(let state): applyPlayback(state, ticket: ticket)
    case .failure(let error): firstError = error
    }
    switch variantResult {
    case .success(let state): applyVariant(state, ticket: ticket)
    case .failure(let error): firstError = firstError ?? error
    }
    // 反映するとエラーの表示が消えるので，エラーは最後に出す。
    if let firstError { applyError(firstError, ticket: ticket) }
  }

  private func fetchPlaybackResult(ticket: Ticket) async -> Result<RemotePlaybackState, Error> {
    do {
      return .success(try await RemoteControlService.fetchState(serverAddress: ticket.serverAddress, session: session))
    } catch {
      return .failure(error)
    }
  }

  private func fetchVariantResult(ticket: Ticket) async -> Result<RemoteVariantState, Error> {
    do {
      return .success(try await RemoteControlService.fetchVariantState(serverAddress: ticket.serverAddress, session: session))
    } catch RemoteControlServiceError.variantRemoteUnsupported {
      // 差分のリモコンを持たない古い ArkServer では，差分は再生していないものとして扱う。
      return .success(.idle)
    } catch {
      return .failure(error)
    }
  }

  func send(action: RemoteControlAction, value: Double? = nil) async {
    guard !isSendingCommand, let ticket = makeTicket() else { return }
    isSendingCommand = true
    defer { isSendingCommand = false }

    do {
      let state = try await RemoteControlService.send(
        RemoteControlCommand(action: action, value: value),
        serverAddress: ticket.serverAddress,
        session: session
      )
      applyPlayback(state, ticket: ticket)
    } catch {
      applyError(error, ticket: ticket)
    }
  }

  // MARK: - 差分切り替え再生

  func sendVariant(action: RemoteVariantControlAction, value: Double? = nil) async {
    guard !isSendingCommand, let ticket = makeTicket() else { return }
    isSendingCommand = true
    defer { isSendingCommand = false }

    do {
      let state = try await RemoteControlService.sendVariant(
        RemoteVariantControlCommand(action: action, value: value),
        serverAddress: ticket.serverAddress,
        session: session
      )
      applyVariant(state, ticket: ticket)
    } catch {
      applyError(error, ticket: ticket)
    }
  }

  /// 選んだ差分を Mac の全画面で走らせる。以後の切り替えは iPhone のリモコンから。
  @discardableResult
  func openVariantOnMac(
    videoIDs: [String],
    serverAddress: String
  ) async -> Bool {
    guard !isSendingCommand else { return false }
    switchServer(to: serverAddress)
    guard let ticket = makeTicket() else { return false }
    isSendingCommand = true
    defer { isSendingCommand = false }

    do {
      try await RemoteControlService.openVariant(videoIDs: videoIDs, serverAddress: serverAddress, session: session)
      errorMessage = nil
      // Mac 側がプレイヤーを組み立てるのを少し待ってから状態を引き直す。
      try? await Task.sleep(nanoseconds: openRefreshDelayNanoseconds)
      if let refreshTicket = makeTicket(),
         let refreshed = try? await RemoteControlService.fetchVariantState(serverAddress: serverAddress, session: session) {
        applyVariant(refreshed, ticket: refreshTicket)
      }
      return true
    } catch {
      applyError(error, ticket: ticket)
      return false
    }
  }

  /// 動画を Mac で再生する。成功したときだけリモコンへ移り，失敗したら理由を返す（操作した画面で出す）。
  /// `startSeconds` を渡すと，その位置から始める（手元で観ていた続き）。
  func openOnMac(
    videoID: String,
    albumID: String?,
    startSeconds: Double? = nil,
    serverAddress: String
  ) async -> MacPlaybackOutcome {
    guard !isSendingCommand else { return .busy }
    switchServer(to: serverAddress)
    guard let ticket = makeTicket() else { return .failed(.other("サーバーアドレスが正しくありません．")) }
    isSendingCommand = true
    defer { isSendingCommand = false }

    do {
      try await RemoteControlService.open(
        videoID: videoID,
        albumID: albumID,
        startSeconds: startSeconds,
        serverAddress: serverAddress,
        session: session
      )
      errorMessage = nil
      try? await Task.sleep(nanoseconds: openRefreshDelayNanoseconds)
      if let refreshTicket = makeTicket(),
         let refreshedState = try? await RemoteControlService.fetchState(serverAddress: serverAddress, session: session) {
        applyPlayback(refreshedState, ticket: refreshTicket)
      }
      return .opened
    } catch {
      applyError(error, ticket: ticket)
      return .failed(MacPlaybackFailure(error))
    }
  }

  // MARK: - 応答の反映

  /// つなぎ先を替える。替わったら前のつなぎ先の応答を捨てる。
  private func switchServer(to address: String?) {
    guard serverAddress != address else { return }
    serverAddress = address
    epoch += 1
    appliedPlaybackSequence = 0
    appliedVariantSequence = 0
  }

  private func makeTicket() -> Ticket? {
    guard let serverAddress else { return nil }
    nextSequence += 1
    return Ticket(sequence: nextSequence, epoch: epoch, serverAddress: serverAddress)
  }

  /// 今のつなぎ先への，まだ捨てていない要求の応答か。
  private func isCurrent(_ ticket: Ticket) -> Bool {
    ticket.epoch == epoch && ticket.serverAddress == serverAddress
  }

  private func applyPlayback(_ state: RemotePlaybackState, ticket: Ticket) {
    guard isCurrent(ticket), ticket.sequence > appliedPlaybackSequence else { return }
    appliedPlaybackSequence = ticket.sequence
    playbackState = state
    errorMessage = nil
  }

  private func applyVariant(_ state: RemoteVariantState, ticket: Ticket) {
    guard isCurrent(ticket), ticket.sequence > appliedVariantSequence else { return }
    appliedVariantSequence = ticket.sequence
    variantState = state
    errorMessage = nil
  }

  /// 失敗も，前のつなぎ先や古い要求のものは出さない（新しい表示の上にエラーが出ないように）。
  /// 同じ番号は出す（1 回の更新で，片方だけ反映できて，もう片方が失敗したとき）。
  private func applyError(_ error: Error, ticket: Ticket) {
    guard isCurrent(ticket),
          ticket.sequence >= max(appliedPlaybackSequence, appliedVariantSequence) else { return }
    errorMessage = Self.displayMessage(for: error)
  }

  static func displayMessage(for error: Error) -> String {
    if let localizedError = error as? LocalizedError,
       let description = localizedError.errorDescription {
      return description
    }
    return "Macとの通信に失敗しました．同じWi-Fiに接続されているか確認してください．"
  }
}
