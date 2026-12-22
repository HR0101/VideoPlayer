import Foundation

/// 「手元で連携」の画面の状態：Mac の字幕を手元で読む・A-B ループ・リアクション（HR0101/ArkServer#147・#153）。
/// 画面を開いている間だけ Mac に問い合わせる（「手元で聴く」は画面を閉じても続くので `WhisperSyncController` が持つ）。
@MainActor
final class CompanionViewModel: ObservableObject {
  /// 最後に受け取った Mac の状態。
  @Published private(set) var state: CompanionState?
  /// 手元に出す字幕（開始の昇順）。
  @Published private(set) var cues: [CompanionCue] = []
  @Published private(set) var isBilingual = false
  /// 字幕を一度でも取りに行き終えたか（「字幕がありません」と「読み込み中」を分ける）。
  @Published private(set) var hasLoadedSubtitles = false
  /// 推定した今の Mac の再生位置（秒）。表示用に 0.25 秒ごとに進める。
  @Published private(set) var macTime: Double = 0
  /// 今の位置に出ている字幕の添字。
  @Published private(set) var activeCueIndex: Int?
  /// 「A にする」で覚えた位置。B を決めたら消す。
  @Published private(set) var markA: Double?
  @Published private(set) var reactions: [CompanionReactionNote] = []
  @Published var reactionMessage = ""
  @Published var reactionAuthor: String
  @Published private(set) var isSending = false
  /// 操作の結果（成功）の短いお知らせ。
  @Published private(set) var notice: String?
  @Published private(set) var errorMessage: String?

  static let reactionAuthorKey = "companionReactionAuthor"

  private let session: URLSession
  private let defaults: UserDefaults
  private let stateIntervalSeconds: Double
  private let displayIntervalSeconds: Double
  private let reactionsEveryTicks: Int
  /// 字幕がまだ無いときに取り直す間隔（Mac が読み込み中かもしれない）。
  private let subtitleRetrySeconds: Double = 3

  private var serverAddress: String?
  private var pollingTask: Task<Void, Never>?
  private var displayTask: Task<Void, Never>?
  /// 状態を受け取った時刻（端末の起動からの秒）と，その要求の往復時間。
  private var receivedUptime: TimeInterval = 0
  private var roundTripSeconds: Double = 0
  private var subtitlesVideoID: String?
  private var subtitlesLoadedUptime: TimeInterval = 0
  private var isLoadingSubtitles = false

  // 古い応答を捨てる（Mac リモコンと同じ考え方）：要求ごとに番号を振り，画面に出したものより古い応答は捨てる。
  // つなぎ先を替えたら `epoch` を進め，前のつなぎ先の応答は捨てる。
  private var nextSequence = 0
  private var appliedSequence = 0
  private var epoch = 0

  init(
    session: URLSession = .shared,
    defaults: UserDefaults = .standard,
    stateIntervalSeconds: Double = 0.5,
    displayIntervalSeconds: Double = 0.25,
    reactionsEveryTicks: Int = 6
  ) {
    self.session = session
    self.defaults = defaults
    self.stateIntervalSeconds = stateIntervalSeconds
    self.displayIntervalSeconds = displayIntervalSeconds
    self.reactionsEveryTicks = max(1, reactionsEveryTicks)
    reactionAuthor = defaults.string(forKey: Self.reactionAuthorKey) ?? ""
  }

  // MARK: - 問い合わせの開始と停止

  func start(serverAddress: String?) {
    guard self.serverAddress != serverAddress || pollingTask == nil else { return }
    stop()
    if self.serverAddress != serverAddress {
      self.serverAddress = serverAddress
      resetForNewServer()
    }
    guard let serverAddress else { return }

    pollingTask = Task { [weak self] in
      var tick = 0
      while !Task.isCancelled {
        guard let self else { return }
        await self.refreshState(serverAddress: serverAddress)
        if tick % self.reactionsEveryTicks == 0 {
          await self.refreshReactions()
        }
        tick += 1
        try? await Task.sleep(for: .seconds(self.stateIntervalSeconds))
      }
    }
    displayTask = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { return }
        self.updateDisplay()
        try? await Task.sleep(for: .seconds(self.displayIntervalSeconds))
      }
    }
  }

  func stop() {
    pollingTask?.cancel()
    pollingTask = nil
    displayTask?.cancel()
    displayTask = nil
    epoch += 1
  }

  private func resetForNewServer() {
    epoch += 1
    appliedSequence = 0
    state = nil
    cues = []
    isBilingual = false
    hasLoadedSubtitles = false
    subtitlesVideoID = nil
    markA = nil
    reactions = []
    activeCueIndex = nil
    errorMessage = nil
    notice = nil
  }

  // MARK: - 状態と字幕

  /// 今の Mac の再生位置の推定（秒）。状態をまだ受け取っていなければ nil。
  func estimatedMacTime(uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double? {
    guard let state, state.isAvailable else { return nil }
    return CompanionClock.macTime(
      state: state,
      roundTripSeconds: roundTripSeconds,
      sinceResponseSeconds: uptime - receivedUptime
    )
  }

  private func updateDisplay() {
    guard let time = estimatedMacTime() else {
      if activeCueIndex != nil { activeCueIndex = nil }
      return
    }
    macTime = time
    let index = CompanionCueSearch.index(in: cues, at: time)
    if index != activeCueIndex { activeCueIndex = index }
  }

  private func refreshState(serverAddress: String) async {
    guard let ticket = makeTicket() else { return }
    let sentAt = ProcessInfo.processInfo.systemUptime
    do {
      let fetched = try await CompanionService.fetchState(serverAddress: serverAddress, session: session)
      apply(fetched, ticket: ticket, roundTrip: ProcessInfo.processInfo.systemUptime - sentAt)
    } catch {
      guard isCurrent(ticket) else { return }
      if case RemoteControlServiceError.authenticationRequired = error {
        errorMessage = RemoteControlViewModel.displayMessage(for: error)
      } else {
        errorMessage = "Macの状態を取得できません．"
      }
    }
  }

  private func apply(_ fetched: CompanionState, ticket: Ticket, roundTrip: Double) {
    guard isCurrent(ticket), ticket.sequence > appliedSequence else { return }
    appliedSequence = ticket.sequence
    state = fetched
    receivedUptime = ProcessInfo.processInfo.systemUptime
    roundTripSeconds = roundTrip
    errorMessage = nil
    if !fetched.isAvailable {
      cues = []
      isBilingual = false
      subtitlesVideoID = nil
      hasLoadedSubtitles = false
      markA = nil
    } else {
      // 動画が変わった，またはまだ字幕が無い（Mac 側が読み込み中かもしれない）ときは取り直す
      let videoChanged = fetched.videoID != subtitlesVideoID
      let retry = cues.isEmpty && receivedUptime - subtitlesLoadedUptime > subtitleRetrySeconds
      if videoChanged {
        markA = nil
        reactions = []
      }
      if videoChanged || retry, !isLoadingSubtitles {
        isLoadingSubtitles = true
        let address = ticket.serverAddress
        Task { await loadSubtitles(serverAddress: address, epoch: ticket.epoch, expectedVideoID: fetched.videoID) }
      }
    }
    updateDisplay()
  }

  private func loadSubtitles(serverAddress: String, epoch requestEpoch: Int, expectedVideoID: String?) async {
    defer { isLoadingSubtitles = false }
    do {
      let subtitles = try await CompanionService.fetchSubtitles(serverAddress: serverAddress, session: session)
      guard requestEpoch == epoch, serverAddress == self.serverAddress else { return }
      cues = CompanionCueSearch.sanitized(subtitles.cues)
      isBilingual = subtitles.isBilingual && !cues.isEmpty
      subtitlesVideoID = subtitles.videoID ?? expectedVideoID
    } catch {
      guard requestEpoch == epoch else { return }
      if !(error is CancellationError) { errorMessage = "字幕を取得できませんでした．" }
    }
    subtitlesLoadedUptime = ProcessInfo.processInfo.systemUptime
    hasLoadedSubtitles = true
    activeCueIndex = nil
    updateDisplay()
  }

  // MARK: - A-B ループと Mac 側の字幕（#147）

  /// 字幕の 1 行をタップしたとき：Mac でその区間をくり返す。
  func loop(_ cue: CompanionCue) async {
    guard let command = CompanionCommand.setABLoop(start: cue.loopStart, end: cue.loopEnd) else { return }
    await send(command, success: "その行をMacでくり返します")
  }

  /// 今の Mac の位置を A にする。
  func markAHere() {
    guard let time = estimatedMacTime() else { return }
    markA = time
    notice = "Aを \(Self.clockText(time)) にしました．Bにする位置で，もう一度押してください"
  }

  /// 今の Mac の位置を B にして，A〜B をくり返す。
  func setBHere() async {
    guard let a = markA, let b = estimatedMacTime() else { return }
    guard let range = CompanionABSelection.range(a: a, b: b, duration: state?.duration ?? 0) else {
      errorMessage = "AとBが近すぎます．\(CompanionABSelection.minimumLoopSeconds)秒以上離してください．"
      return
    }
    guard let command = CompanionCommand.setABLoop(start: range.lowerBound, end: range.upperBound) else { return }
    if await send(command, success: "A-B ループを始めました") { markA = nil }
  }

  func cancelMarkA() {
    markA = nil
    notice = nil
  }

  func clearLoop() async {
    await send(.clearABLoop, success: "ループをやめました")
  }

  func setMacSubtitleHidden(_ hidden: Bool) async {
    await send(
      .setSubtitleOverlayHidden(hidden),
      success: hidden ? "Macの画面の字幕を隠しました" : "Macの画面の字幕を戻しました"
    )
  }

  @discardableResult
  private func send(_ command: CompanionCommand, success: String) async -> Bool {
    guard !isSending, let ticket = makeTicket() else { return false }
    isSending = true
    defer { isSending = false }
    let sentAt = ProcessInfo.processInfo.systemUptime
    do {
      let updated = try await CompanionService.send(command, serverAddress: ticket.serverAddress, session: session)
      apply(updated, ticket: ticket, roundTrip: ProcessInfo.processInfo.systemUptime - sentAt)
      notice = success
      return true
    } catch {
      guard isCurrent(ticket) else { return false }
      errorMessage = Self.commandFailureMessage(for: error)
      return false
    }
  }

  static func commandFailureMessage(for error: Error) -> String {
    switch error {
    case RemoteControlServiceError.serverRejected(409, _):
      return "Macで再生中の動画がないか，その区間ではループできません．"
    case RemoteControlServiceError.authenticationRequired:
      return RemoteControlViewModel.displayMessage(for: error)
    default:
      return "Macに送れませんでした．"
    }
  }

  // MARK: - リアクション（#153）

  func sendReaction(_ emoji: String) async {
    guard let serverAddress,
          let reaction = CompanionReactionRequest(emoji: emoji, message: reactionMessage, author: reactionAuthor) else { return }
    defaults.set(reaction.author, forKey: Self.reactionAuthorKey)
    let requestEpoch = epoch
    do {
      try await CompanionService.sendReaction(reaction, serverAddress: serverAddress, session: session)
      guard requestEpoch == epoch else { return }
      reactionMessage = ""
      notice = "\(emoji) をMacの画面に送りました"
      await refreshReactions()
    } catch {
      guard requestEpoch == epoch else { return }
      switch error {
      case RemoteControlServiceError.serverRejected(409, _):
        errorMessage = "Macで再生中の動画はありません．"
      case RemoteControlServiceError.authenticationRequired:
        errorMessage = RemoteControlViewModel.displayMessage(for: error)
      default:
        errorMessage = "リアクションを送れませんでした．"
      }
    }
  }

  func refreshReactions() async {
    guard let serverAddress else { return }
    let requestEpoch = epoch
    guard let notes = try? await CompanionService.fetchReactions(serverAddress: serverAddress, session: session),
          requestEpoch == epoch else { return }
    // 再生中の動画のものだけ（サーバーは動画が変わると捨てるが，切り替わりの瞬間に備える）
    let videoID = state?.videoID
    let filtered = notes.filter { videoID == nil || $0.videoID == videoID }
    if filtered != reactions { reactions = filtered }
  }

  func clearNotice() {
    notice = nil
  }

  func clearError() {
    errorMessage = nil
  }

  // MARK: - 応答の番号

  private struct Ticket {
    let sequence: Int
    let epoch: Int
    let serverAddress: String
  }

  private func makeTicket() -> Ticket? {
    guard let serverAddress else { return nil }
    nextSequence += 1
    return Ticket(sequence: nextSequence, epoch: epoch, serverAddress: serverAddress)
  }

  private func isCurrent(_ ticket: Ticket) -> Bool {
    ticket.epoch == epoch && ticket.serverAddress == serverAddress
  }

  // MARK: - 表示

  static func clockText(_ seconds: Double) -> String {
    guard seconds.isFinite else { return "0:00" }
    let total = max(Int(seconds), 0)
    let hours = total / 3_600
    let minutes = total % 3_600 / 60
    let remaining = total % 60
    if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, remaining) }
    return String(format: "%d:%02d", minutes, remaining)
  }
}
