import AVFoundation
import Foundation
import UIKit

/// 「手元で聴く」（HR0101/ArkServer#152）。Mac を消音にして，同じ動画の音声を iPhone で鳴らし，Mac の再生位置に合わせ続ける。
///
/// - 1 秒ごとに Mac の位置を問い合わせ（端末 ID を付けるので，サーバーは便りとして数える），往復時間の半分を足して補正する。
///   大きなずれは飛び，小さなずれは再生速度を 0.98〜1.02 倍にして寄せる（計算は `WhisperSync`）。
/// - リモコンの画面を閉じても聴き続けられるよう，アプリに 1 つだけ置く。
/// - やめるとき・つなぎ先が替わったとき・アプリを終えるときは，サーバーに「やめた」を送る（届かなくても 15 秒でサーバーが外す）。
@MainActor
final class WhisperSyncController: ObservableObject {
  static let shared = WhisperSyncController()

  static let deviceIDKey = "companionDeviceID"
  static let offsetKey = "whisperOffsetMilliseconds"
  /// 続けてこの回数 Mac に届かなければ，聴くのをやめる（Mac 側ではとうに外れている）。
  static let maxConsecutiveFailures = 15

  @Published private(set) var isListening = false
  @Published private(set) var isStarting = false
  @Published private(set) var statusMessage = ""
  @Published private(set) var isError = false
  /// Mac とのずれ（ミリ秒。正なら手元が遅れている）。
  @Published private(set) var driftMilliseconds: Int?
  /// イヤホンの遅れの手動補正（ミリ秒。正の値は音を先に出す）。端末に保存する。
  @Published var offsetMilliseconds: Double {
    didSet {
      // 自分の didSet の中での代入は，もう一度 didSet を呼ばない
      let clamped = WhisperSync.clampedOffset(offsetMilliseconds)
      if clamped != offsetMilliseconds { offsetMilliseconds = clamped }
      defaults.set(clamped, forKey: Self.offsetKey)
    }
  }

  /// 聴いている相手の Mac。
  private(set) var serverAddress: String?
  private var player: AVPlayer?
  private var videoID: String?
  private var loopTask: Task<Void, Never>?
  private var consecutiveFailures = 0
  /// 通信が途切れた後は，サーバーが聴き手から外しているかもしれないので，名乗り直す。
  private var needsRejoin = false
  private var terminationObserver: NSObjectProtocol?

  private let session: URLSession
  private let defaults: UserDefaults

  init(session: URLSession = .shared, defaults: UserDefaults = .standard) {
    self.session = session
    self.defaults = defaults
    offsetMilliseconds = WhisperSync.clampedOffset(defaults.double(forKey: Self.offsetKey))
    terminationObserver = NotificationCenter.default.addObserver(
      forName: UIApplication.willTerminateNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.sendLeaveBeforeTermination() }
    }
  }

  /// この端末の ID（一度作ったら保存して使い続ける）。
  var deviceID: String {
    let id = CompanionDeviceID.resolve(
      saved: defaults.string(forKey: Self.deviceIDKey),
      randomPart: UUID().uuidString
    )
    defaults.set(id, forKey: Self.deviceIDKey)
    return id
  }

  // MARK: - 始める・やめる

  func start(serverAddress: String) async {
    guard !isListening, !isStarting else { return }
    isStarting = true
    defer { isStarting = false }
    setStatus("手元で聴く準備をしています…")

    do {
      let state = try await CompanionService.fetchState(serverAddress: serverAddress, session: session)
      guard state.isAvailable, let videoID = state.videoID else {
        setStatus("Macで再生中の動画はありません．", isError: true)
        return
      }
      try await CompanionService.listen(deviceID: deviceID, active: true, serverAddress: serverAddress, session: session)

      let player = AVPlayer()
      // 音声だけを使う。画面を消しても，ほかのアプリに移っても鳴らし続ける。
      player.preventsDisplaySleepDuringVideoPlayback = false
      player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
      self.player = player
      self.serverAddress = serverAddress
      self.videoID = nil
      consecutiveFailures = 0
      needsRejoin = false
      isListening = true
      load(videoID: videoID, serverAddress: serverAddress, into: player)
      setStatus("音声を読み込んでいます…")

      loopTask = Task { [weak self] in
        while !Task.isCancelled {
          guard let self, self.isListening else { return }
          await self.tick(serverAddress: serverAddress)
          try? await Task.sleep(for: .seconds(WhisperSync.pollIntervalSeconds))
        }
      }
    } catch {
      switch error {
      case RemoteControlServiceError.authenticationRequired:
        setStatus(RemoteControlViewModel.displayMessage(for: error), isError: true)
      case RemoteControlServiceError.serverRejected(409, _):
        setStatus("Macで再生中の動画がないか，同時に聴ける端末の数を超えています．", isError: true)
      default:
        setStatus("手元で聴くのを始められませんでした．", isError: true)
      }
    }
  }

  /// 聴くのをやめる。`notifyServer` が true なら，サーバーに「やめた」を送る（最後の 1 台なら Mac の消音が戻る）。
  func stop(notifyServer: Bool = true, message: String = "") {
    loopTask?.cancel()
    loopTask = nil
    player?.pause()
    player?.replaceCurrentItem(with: nil)
    player = nil
    videoID = nil
    driftMilliseconds = nil
    let address = serverAddress
    serverAddress = nil
    let wasListening = isListening
    isListening = false
    setStatus(message)

    guard notifyServer, wasListening, let address else { return }
    let id = deviceID
    let session = session
    Task {
      _ = try? await CompanionService.listen(deviceID: id, active: false, serverAddress: address, session: session)
    }
  }

  /// つなぎ先の Mac が替わった（切れた）。前の Mac で聴いていれば，やめたことを伝えてやめる。
  func serverAddressChanged(to address: String?) {
    guard isListening, address != serverAddress else { return }
    stop(notifyServer: true, message: "Macとの接続が替わったので，手元で聴くのをやめました．")
  }

  /// アプリを終えるとき。応答は待てないので，要求を投げるだけ投げる。
  private func sendLeaveBeforeTermination() {
    guard isListening, let address = serverAddress,
          let request = try? CompanionService.listenRequest(deviceID: deviceID, active: false, serverAddress: address)
    else { return }
    session.dataTask(with: request).resume()
    player?.pause()
  }

  // MARK: - 合わせ続ける

  private func tick(serverAddress address: String) async {
    guard let player else { return }
    let sentAt = ProcessInfo.processInfo.systemUptime
    let state: CompanionState
    do {
      state = try await CompanionService.fetchState(serverAddress: address, listener: deviceID, session: session)
    } catch {
      guard isListening, self.player === player else { return }
      if case RemoteControlServiceError.authenticationRequired = error {
        stop(notifyServer: false, message: RemoteControlViewModel.displayMessage(for: error))
        return
      }
      consecutiveFailures += 1
      needsRejoin = true
      if consecutiveFailures >= Self.maxConsecutiveFailures {
        stop(notifyServer: true, message: "Macにつながらないので，手元で聴くのをやめました．")
      } else {
        setStatus("Macの状態を取得できません．再接続を待っています…", isError: true)
      }
      return
    }
    let receivedAt = ProcessInfo.processInfo.systemUptime
    // 待っている間にやめた・替わった
    guard isListening, self.player === player, serverAddress == address else { return }
    consecutiveFailures = 0

    guard state.isAvailable, let currentVideoID = state.videoID else {
      stop(notifyServer: true, message: "Macの再生が終わったので，手元で聴くのをやめました．")
      return
    }
    if needsRejoin {
      needsRejoin = false
      _ = try? await CompanionService.listen(deviceID: deviceID, active: true, serverAddress: address, session: session)
      guard isListening, self.player === player else { return }
    }
    if currentVideoID != videoID {
      // Mac で次の動画へ移った
      load(videoID: currentVideoID, serverAddress: address, into: player)
    }
    guard let item = player.currentItem, item.status == .readyToPlay else {
      if player.currentItem?.status == .failed {
        setStatus("音声を読み込めませんでした．", isError: true)
      } else {
        setStatus("音声を読み込んでいます…")
      }
      return
    }
    disableVideoTracks(of: item)

    guard let target = WhisperSync.target(
      state: state,
      roundTripSeconds: receivedAt - sentAt,
      sinceResponseSeconds: ProcessInfo.processInfo.systemUptime - receivedAt,
      offsetMilliseconds: offsetMilliseconds
    ) else { return }
    let plan = WhisperSync.plan(
      target: target,
      local: player.currentTime().seconds,
      macRate: state.rate,
      isPlaying: state.isPlaying
    )
    if let seekTo = plan.seekTo {
      _ = await player.seek(
        to: CMTime(seconds: seekTo, preferredTimescale: 600),
        toleranceBefore: .zero,
        toleranceAfter: .zero
      )
      guard isListening, self.player === player else { return }
    }
    if plan.pause {
      if player.rate != 0 { player.pause() }
      driftMilliseconds = nil
      setStatus("Macが一時停止中です．")
    } else {
      // rate を入れると再生も始まる
      player.rate = Float(plan.rate)
      let local = player.currentTime().seconds
      driftMilliseconds = local.isFinite ? Int(((target - local) * 1000).rounded()) : nil
      setStatus("手元で再生中（Macは消音中）")
    }
  }

  private func load(videoID: String, serverAddress: String, into player: AVPlayer) {
    self.videoID = videoID
    guard let url = ServerAuth.mediaURL(address: serverAddress, path: "/video/\(videoID)") else {
      player.replaceCurrentItem(with: nil)
      return
    }
    let item = AVPlayerItem(asset: ServerAuth.mediaAsset(url: url, address: serverAddress))
    player.replaceCurrentItem(with: item)
  }

  /// 映像は使わないので，読み込めたら映像のトラックを止める（デコードの手間を省く）。
  private func disableVideoTracks(of item: AVPlayerItem) {
    for track in item.tracks where track.isEnabled && track.assetTrack?.mediaType == .video {
      track.isEnabled = false
    }
  }

  private func setStatus(_ message: String, isError: Bool = false) {
    if statusMessage != message { statusMessage = message }
    if self.isError != isError { self.isError = isError }
  }
}
