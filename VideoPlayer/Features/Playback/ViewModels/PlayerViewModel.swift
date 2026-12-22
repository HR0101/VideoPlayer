import AVKit
import Combine

@MainActor
final class PlayerViewModel: ObservableObject {
    @Published var player = AVPlayer()
    @Published var playbackError: String?
    @Published var isPlaying = false
    @Published var isReadyToPlay = false

    @Published var currentTime: Double = 0
    @Published var duration: Double = 0

    var onEnded: (() -> Void)?
    /// HLS などに切り替えたあと，いま再生中のものが読めなくなったときに呼ぶ（呼び出し側がオリジナルへ戻す）．
    var onCurrentItemFailed: (() -> Void)?

    private let serverAddress: String?
    private var cancellables = Set<AnyCancellable>()
    private var timeObserverToken: Any?
    private var endObserver: NSObjectProtocol?
    private var lastFastSeekTime = Date.distantPast
    /// `switchSourceWhenReady` で待っている切り替え．ほかの切り替えが始まったら nil にして，待っている方を捨てる．
    private var pendingSourceToken: UUID?
    private var itemFailureObservation: AnyCancellable?

    init(videoURL: URL, serverAddress: String? = nil, startAt: Double = 0) {
        self.serverAddress = serverAddress
        addPeriodicObserver()
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main
        ) { [weak self] notification in
            guard let self,
                  let endedItem = notification.object as? AVPlayerItem,
                  endedItem === self.player.currentItem else { return }
            Task { @MainActor in self.onEnded?() }
        }
        setupPlayer(with: videoURL, startAt: startAt)
    }

    private func addPeriodicObserver() {
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self = self else { return }
            Task { @MainActor in
                self.currentTime = time.seconds.isFinite ? time.seconds : 0
                if let dur = self.player.currentItem?.duration.seconds, dur.isFinite, dur > 0 {
                    self.duration = dur
                }
            }
        }
    }

    private func setupPlayer(with url: URL, startAt: Double = 0) {
        Task {
            do {
                let asset = ServerAuth.mediaAsset(url: url, address: serverAddress)
                let isPlayable = try await asset.load(.isPlayable)

                guard isPlayable else { throw URLError(.cannotDecodeContentData) }
                do {
                    let playerItem = AVPlayerItem(asset: asset)
                    self.player.replaceCurrentItem(with: playerItem)
                    if startAt > 0 {
                        let target = CMTime(seconds: startAt, preferredTimescale: 600)
                        await self.player.seek(to: target)
                    }

                    player.publisher(for: \.rate)
                        .map { $0 > 0 }
                        .sink { [weak self] playing in self?.isPlaying = playing }
                        .store(in: &cancellables)

                    self.isReadyToPlay = true
                    player.play()
                }
            } catch {
                playbackError = "動画を開けません．接続とファイル形式を確認してください．"
            }
        }
    }

    func changeQuality(to newURL: URL) {
        pendingSourceToken = nil
        itemFailureObservation = nil
        let currentTime = player.currentTime()
        let wasPlaying = isPlaying

        Task {
            do {
                let asset = ServerAuth.mediaAsset(url: newURL, address: serverAddress)
                let isPlayable = try await asset.load(.isPlayable)
                guard isPlayable else { throw URLError(.cannotDecodeContentData) }
                do {
                    let playerItem = AVPlayerItem(asset: asset)
                    self.player.replaceCurrentItem(with: playerItem)

                    await self.player.seek(to: currentTime, toleranceBefore: .zero, toleranceAfter: .zero)

                    if wasPlaying {
                        self.player.play()
                    }
                }
            } catch {
                print("Error changing quality: \(error)")
            }
        }
    }

    func changeVideo(to newURL: URL, startAt: Double = 0) {
        pendingSourceToken = nil
        itemFailureObservation = nil
        playbackError = nil
        isReadyToPlay = false
        currentTime = 0
        duration = 0
        Task {
            do {
                let asset = ServerAuth.mediaAsset(url: newURL, address: serverAddress)
                let isPlayable = try await asset.load(.isPlayable)
                guard isPlayable else { throw URLError(.cannotDecodeContentData) }
                do {
                    let playerItem = AVPlayerItem(asset: asset)
                    self.player.replaceCurrentItem(with: playerItem)
                    let target = CMTime(seconds: max(0, startAt), preferredTimescale: 600)
                    await self.player.seek(to: target)
                    self.isReadyToPlay = true
                    self.player.play()
                }
            } catch {
                playbackError = "動画を切り替えられませんでした．"
            }
        }
    }

    /// 新しいソース（HLS など）を裏で読み込み，再生できる状態になってから今の位置で差し替える．
    /// 待っている間は今の再生を続けるので，間に合わない・失敗したときは何もせずにそのまま見続けられる．
    /// - Parameter timeout: 再生できる状態になるのを待つ上限（秒）．
    func switchSourceWhenReady(to newURL: URL, timeout: TimeInterval) async -> RemoteHLSPlayback.SwitchOutcome {
        let token = UUID()
        pendingSourceToken = token
        let asset = ServerAuth.mediaAsset(url: newURL, address: serverAddress)
        let item = AVPlayerItem(asset: asset)
        // AVPlayerItem は AVPlayer につないだときだけ読み込みが進むので，音を消した別の AVPlayer で先に読ませる．
        let preroll = AVPlayer(playerItem: item)
        preroll.isMuted = true
        let deadline = Date().addingTimeInterval(timeout)

        while item.status == .unknown {
            if Task.isCancelled || pendingSourceToken != token {
                preroll.replaceCurrentItem(with: nil)
                return .superseded
            }
            if Date() >= deadline {
                preroll.replaceCurrentItem(with: nil)
                if pendingSourceToken == token { pendingSourceToken = nil }
                return .timedOut
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        // 1 つの AVPlayerItem は同時に 1 つの AVPlayer にしかつなげないので，先に外す．
        preroll.replaceCurrentItem(with: nil)
        guard !Task.isCancelled, pendingSourceToken == token else { return .superseded }
        pendingSourceToken = nil
        guard item.status == .readyToPlay else { return .failed }

        let resumeTime = player.currentTime()
        let wasPlaying = player.rate > 0 || player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        player.replaceCurrentItem(with: item)
        observeFailure(of: item)
        await player.seek(to: resumeTime, toleranceBefore: .zero, toleranceAfter: .zero)
        if wasPlaying { player.play() }
        return .ready
    }

    /// 差し替えたものが途中で読めなくなったら `onCurrentItemFailed` を呼ぶ．
    private func observeFailure(of item: AVPlayerItem) {
        let failedStatus = item.publisher(for: \.status)
            .filter { $0 == .failed }
            .map { _ in () }
        let failedToEnd = NotificationCenter.default
            .publisher(for: .AVPlayerItemFailedToPlayToEndTime, object: item)
            .map { _ in () }
        itemFailureObservation = failedStatus.merge(with: failedToEnd)
            .first()
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] _ in
                Task { @MainActor in
                    guard let self, let item, item === self.player.currentItem else { return }
                    self.itemFailureObservation = nil
                    self.onCurrentItemFailed?()
                }
            }
    }

    func seek(toSeconds seconds: Double) {
        let safeSeconds = duration > 0.2 ? min(seconds, duration - 0.1) : seconds
        let target = CMTime(seconds: max(0, safeSeconds), preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func fastSeek(toSeconds seconds: Double) {
        let now = Date()
        guard now.timeIntervalSince(lastFastSeekTime) > 0.15 else { return }
        lastFastSeekTime = now
        
        let safeSeconds = duration > 0.2 ? min(seconds, duration - 0.1) : seconds
        let target = CMTime(seconds: max(0, safeSeconds), preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .positiveInfinity, toleranceAfter: .positiveInfinity)
    }

    func restart() {
        player.seek(to: .zero)
        player.play()
    }

    func shutdown() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
            timeObserverToken = nil
        }
        if let endObserver = endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        onEnded = nil
        onCurrentItemFailed = nil
        pendingSourceToken = nil
        itemFailureObservation = nil
        cancellables.forEach { $0.cancel() }
        cancellables.removeAll()
    }
}
