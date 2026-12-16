import SwiftUI
import AVKit
import UIKit
import Combine

// MARK: - AVPlayerLayer の素のサーフェス（OS標準コントロールなし）
// カスタムコントロールを重ねるためのプレイヤー表示ビュー
struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    var pictureInPicture: PictureInPictureSupport? = nil
    var videoGravity: AVLayerVideoGravity = .resizeAspect

    final class PlayerContainerUIView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> PlayerContainerUIView {
        let view = PlayerContainerUIView()
        view.backgroundColor = .clear
        view.playerLayer.player = player
        view.playerLayer.videoGravity = videoGravity
        pictureInPicture?.attach(view.playerLayer)
        return view
    }

    func updateUIView(_ uiView: PlayerContainerUIView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
        if uiView.playerLayer.videoGravity != videoGravity {
            uiView.playerLayer.videoGravity = videoGravity
        }
    }
}

struct CustomVideoPlayerContainer: View {
    @Environment(\.dismiss) private var dismiss
    let videoURL: URL
    /// サーバーのメディア ID。端末に保存したサーバーの動画を見るときに渡すと，視聴位置と履歴を同期に載せる（#132）。
    let syncID: String?
    /// サーバーの動画をそのまま再生するときの，サーバーとメディア ID（認証とチャプターの絵に使う）。
    let remote: (address: String, id: String)?
    /// 続きから再生する位置。
    private let startAt: Double
    /// 続きの位置まで進んだか（読み込み直後の 0 秒で，続きの位置を上書きしないため）。
    @State private var reachedStart = false
    @StateObject private var playerManager: PlayerViewModel

    init(videoURL: URL, syncID: String? = nil, remote: (address: String, id: String)? = nil) {
        self.videoURL = videoURL
        self.syncID = syncID
        self.remote = remote
        let startAt = syncID.flatMap { PlaybackSyncService.shared.resumeTime(videoID: $0) } ?? 0
        self.startAt = startAt
        _playerManager = StateObject(wrappedValue: PlayerViewModel(videoURL: videoURL, serverAddress: remote?.address, startAt: startAt))
    }

    var body: some View {
      GeometryReader { geo in
        if geo.size.width > geo.size.height {
          LandscapePlayer(manager: playerManager, close: { dismiss() })
        } else {
          VideoStage(manager: playerManager, source: chapterSource, close: { dismiss() })
        }
      }
        .onAppear { startRecording() }
        .onReceive(playerManager.$currentTime) { time in
          guard let syncID, playerManager.isReadyToPlay else { return }
          if !reachedStart {
            guard time >= startAt - 1 else { return }
            reachedStart = true
          }
          PlaybackSyncService.shared.recordProgress(videoID: syncID, time: time)
        }
        .onDisappear {
          saveProgress()
          playerManager.shutdown()
        }
    }

    private var chapterSource: ChapterSource {
      if let remote { return .remote(remote.address, remote.id) }
      return .local(videoURL)
    }

    /// 履歴に載せ，見終わったら続きの位置を消す。オフラインでも端末に残り，つないだときに送る。
    private func startRecording() {
      guard let syncID else { return }
      PlaybackHistoryManager.shared.saveLastPlayed(id: syncID)
      playerManager.onEnded = { PlaybackSyncService.shared.clearProgress(videoID: syncID) }
    }

    private func saveProgress() {
      guard let syncID, reachedStart else { return }
      let time = playerManager.currentTime
      let duration = playerManager.duration
      if duration > 0, time >= duration - 1 {
        PlaybackSyncService.shared.clearProgress(videoID: syncID)
      } else {
        PlaybackSyncService.shared.recordProgress(videoID: syncID, time: time, force: true)
      }
    }
}

@MainActor
final class PictureInPictureSupport: ObservableObject {
  private var controller: AVPictureInPictureController?
  @Published private(set) var available = false

  func attach(_ layer: AVPlayerLayer) {
    guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
    controller = AVPictureInPictureController(playerLayer: layer)
    controller?.canStartPictureInPictureAutomaticallyFromInline = true
    controller?.publisher(for: \.isPictureInPicturePossible)
      .receive(on: DispatchQueue.main)
      .assign(to: &$available)
  }

  func start() {
    guard controller?.isPictureInPicturePossible == true else { return }
    controller?.startPictureInPicture()
  }
}

enum ChapterSource: Hashable {
  case local(URL)
  case remote(String, String)
}

enum ChapterTimeline {
  static let count = 10

  static func start(_ index: Int, duration: Double) -> Double {
    duration * Double(index) / Double(count)
  }

  static func index(at time: Double, duration: Double) -> Int {
    guard duration.isFinite, duration > 0, time.isFinite else { return 0 }
    let fraction = min(1, max(0, time / duration))
    return min(count - 1, Int(fraction * Double(count)))
  }
}

struct VideoStage: View {
  @ObservedObject var manager: PlayerViewModel
  let source: ChapterSource
  let close: () -> Void
  @StateObject private var pip = PictureInPictureSupport()
  @State private var hidden = false

  var body: some View {
    VStack(spacing: 0) {
      ZStack {
        Color.black
        PlayerLayerView(player: manager.player, pictureInPicture: pip)
        if let error = manager.playbackError {
          Text(error).foregroundStyle(.white).padding()
        } else if !manager.isReadyToPlay {
          ProgressView().tint(.white)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .clipped()
      .contentShape(Rectangle())
      .holdForDoubleSpeed(player: manager.player) { withArkAnimation { hidden.toggle() } }
      .accessibilityAddTraits(.isButton)
      .accessibilityLabel(hidden ? "操作パネルを表示" : "操作パネルを隠す")
      if !hidden {
        VideoControlPanel(manager: manager, pip: pip, source: source, close: close)
          .id(source)
      }
    }
    .background(Color.black.ignoresSafeArea())
  }
}

private struct VideoControlPanel: View {
  @ObservedObject var manager: PlayerViewModel
  @ObservedObject var pip: PictureInPictureSupport
  let source: ChapterSource
  let close: () -> Void
  @State private var draft: Double?
  private let skip: Double = 10
  private var position: Double { draft ?? manager.currentTime }
  private var duration: Double { manager.duration }
  private var active: Int { ChapterTimeline.index(at: position, duration: duration) }

  var body: some View {
    VStack(spacing: 0) {
      buttons
      timeline
      chapters
    }
    .padding(.horizontal, 12).padding(.bottom, 6)
    .background(ArkTheme.surface)
  }

  private var buttons: some View {
    HStack(spacing: 0) {
      control("閉じる", "xmark", action: close)
      Spacer(minLength: 0)
      control("10秒戻る", "gobackward.10") { manager.seek(toSeconds: position - skip) }
      control(manager.isPlaying ? "一時停止" : "再生", manager.isPlaying ? "pause.fill" : "play.fill") {
        if manager.isPlaying { manager.player.pause() }
        else if duration > 0 && position >= duration - 0.1 { manager.restart() }
        else { manager.player.play() }
      }
      control("10秒進む", "goforward.10") { manager.seek(toSeconds: position + skip) }
      Spacer(minLength: 0)
      if pip.available {
        control("ピクチャ・イン・ピクチャ", "pip.enter") { pip.start() }
      }
      VideoRoutePicker().frame(width: ArkTheme.hitTarget, height: ArkTheme.hitTarget)
    }
  }

  private func control(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: icon).font(.title3.weight(.medium)).minimumTapTarget()
    }.foregroundStyle(ArkTheme.ink).accessibilityLabel(title)
  }

  private var timeline: some View {
    HStack(spacing: 8) {
      Text(position.mediaDurationText)
      Slider(value: Binding(get: { min(position, duration) }, set: { draft = $0 }),
             in: 0...max(0.01, duration)) { editing in
        if !editing, let value = draft {
          manager.seek(toSeconds: value)
          draft = nil
        }
      }
      .accessibilityLabel("再生位置")
      .accessibilityValue(position.mediaDurationText)
      .disabled(duration <= 0)
      Text(duration.mediaDurationText)
    }
    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
    .frame(minHeight: ArkTheme.hitTarget)
  }

  private var chapters: some View {
    ScrollViewReader { reader in
      ScrollView(.horizontal) {
        LazyHStack(spacing: 6) {
          ForEach(0..<ChapterTimeline.count, id: \.self) { index in
            let seconds = ChapterTimeline.start(index, duration: duration)
            Button {
              Haptics.light()
              manager.seek(toSeconds: seconds)
            } label: {
              ChapterFrame(source: source, seconds: seconds)
                .frame(width: 112, height: 63)
                .clipShape(RoundedRectangle(cornerRadius: ArkTheme.radiusS))
                .overlay(alignment: .bottomTrailing) {
                  Text(seconds.mediaDurationText).font(.caption2.bold().monospacedDigit())
                    .foregroundStyle(.white).padding(.horizontal, 5).padding(.vertical, 2)
                    .background(.black.opacity(0.72), in: Capsule()).padding(4)
                }
                .overlay {
                  RoundedRectangle(cornerRadius: ArkTheme.radiusS)
                    .strokeBorder(index == active ? ArkTheme.accent : .clear, lineWidth: 2)
                }
            }
            .id(index).buttonStyle(.plain).disabled(duration <= 0)
            .accessibilityLabel("\(index + 1)区間目，\(seconds.mediaDurationText)に移動")
          }
        }
      }
      .frame(height: 63)
      .scrollIndicators(.hidden)
      .onChange(of: active, initial: true) { _, index in
        withArkAnimation { reader.scrollTo(index, anchor: .center) }
      }
    }
  }
}

private struct ChapterFrame: View {
  let source: ChapterSource
  let seconds: Double
  @State private var frame: UIImage?
  @State private var failed = false

  var body: some View {
    ArkTheme.control.overlay {
      switch source {
      case let .remote(address, id):
        AsyncImage(url: ServerAuth.mediaURL(address: address, path: "/thumbnail/\(id)",
                                            query: [URLQueryItem(name: "time", value: String(Int(seconds)))])) { phase in
          if let image = phase.image { image.resizable().scaledToFill() }
          else if phase.error != nil { Image(systemName: "film") }
          else { ProgressView() }
        }
      case let .local(url):
        Group {
          if let frame { Image(uiImage: frame).resizable().scaledToFill() }
          else if failed { Image(systemName: "film") }
          else { ProgressView() }
        }
        .task(id: seconds) {
          let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
          generator.appliesPreferredTrackTransform = true
          generator.maximumSize = CGSize(width: 336, height: 189)
          do {
            let result = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600))
            if !Task.isCancelled { frame = UIImage(cgImage: result.image) }
          } catch { if !Task.isCancelled { failed = true } }
        }
      }
    }.clipped()
  }
}

private struct VideoRoutePicker: UIViewRepresentable {
  func makeUIView(context: Context) -> AVRoutePickerView {
    let picker = AVRoutePickerView()
    picker.prioritizesVideoDevices = true
    picker.tintColor = .label
    return picker
  }

  func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

// 通常動画とショートで同じ長押し・解除処理を使う．
@MainActor
final class HoldPlaybackSpeed: ObservableObject {
  static let fastRate: Float = 2
  @Published private(set) var active = false
  private weak var player: AVPlayer?
  private weak var item: AVPlayerItem?
  private var previousRate: Float = 1

  func begin(_ player: AVPlayer) {
    guard !active, player.rate > 0, let item = player.currentItem,
          item.status == .readyToPlay else { return }
    self.player = player
    self.item = item
    previousRate = player.rate
    // 音程を維持しながら音声の時間軸だけを圧縮する．
    item.audioTimePitchAlgorithm = .spectral
    player.rate = Self.fastRate
    active = true
  }

  func end() {
    guard active else { return }
    // 途中で一時停止した場合や別の動画に移った場合には再生を開始しない．
    if let player, let item, player.currentItem === item, player.rate == Self.fastRate {
      player.rate = previousRate
    }
    player = nil
    item = nil
    active = false
  }
}

extension View {
  func holdForDoubleSpeed(player: AVPlayer, tap: @escaping () -> Void) -> some View {
    modifier(HoldSpeedModifier(player: player, tap: tap))
  }
}

private struct HoldSpeedModifier: ViewModifier {
  let player: AVPlayer
  let tap: () -> Void
  @Environment(\.scenePhase) private var phase
  @StateObject private var speed = HoldPlaybackSpeed()
  @GestureState private var holding = false
  private let threshold: Double = 0.35
  private let movement: CGFloat = 14

  func body(content: Content) -> some View {
    // 縦スワイプが始まれば長押しは失敗し，指が離れた場合もGestureStateが解除される．
    let hold = LongPressGesture(minimumDuration: threshold, maximumDistance: movement)
      .sequenced(before: DragGesture(minimumDistance: 0))
      .updating($holding) { value, state, _ in
        if case .second(true, _) = value { state = true }
      }
    content
      .contentShape(Rectangle())
      .simultaneousGesture(hold.exclusively(before: TapGesture()).onEnded { result in
        if case .second = result { tap() }
      })
      .onChange(of: holding) { _, pressed in
        if pressed && phase == .active { speed.begin(player) } else { speed.end() }
      }
      .onChange(of: phase) { _, next in
        if next != .active { speed.end() }
      }
      .onChange(of: ObjectIdentifier(player)) { _, _ in speed.end() }
      .onReceive(player.publisher(for: \.currentItem, options: [.new]).receive(on: DispatchQueue.main)) { _ in
        speed.end()
      }
      .onDisappear { speed.end() }
      .overlay(alignment: .top) {
        if speed.active {
          Label("2×", systemImage: "forward.fill")
            .font(.subheadline.bold().monospacedDigit()).foregroundStyle(.white)
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(.black.opacity(0.65), in: Capsule())
            .padding(.top, 12).allowsHitTesting(false)
            .accessibilityLabel("2倍速")
        }
      }
  }
}


// 全画面の間だけホームインジケータの自動非表示を要求する．
final class LandscapeHost: UIHostingController<LandscapeContent> {
  override var prefersHomeIndicatorAutoHidden: Bool { true }
  override var prefersStatusBarHidden: Bool { true }
  override var childForHomeIndicatorAutoHidden: UIViewController? { nil }
}

struct LandscapePlayer: UIViewControllerRepresentable {
  let manager: PlayerViewModel
  let close: () -> Void

  final class Presenter: UIViewController {
    var host: LandscapeHost?

    override func viewDidAppear(_ animated: Bool) {
      super.viewDidAppear(animated)
      guard let host, presentedViewController == nil, host.presentingViewController == nil else { return }
      // 下の再生画面を破棄せず，同じAVPlayerと再生位置を引き継ぐ．
      host.modalPresentationStyle = .overFullScreen
      host.modalPresentationCapturesStatusBarAppearance = true
      present(host, animated: false)
    }
  }

  func makeUIViewController(context: Context) -> Presenter {
    let presenter = Presenter()
    presenter.view.backgroundColor = .black
    presenter.host = LandscapeHost(rootView: LandscapeContent(manager: manager, close: close))
    return presenter
  }

  func updateUIViewController(_ controller: Presenter, context: Context) {}

  static func dismantleUIViewController(_ controller: Presenter, coordinator: ()) {
    let host = controller.host
    controller.host = nil
    if host?.presentingViewController != nil { host?.dismiss(animated: false) }
  }
}

private struct NativeLandscapeVideo: UIViewControllerRepresentable {
  let player: AVPlayer

  func makeUIViewController(context: Context) -> AVPlayerViewController {
    let controller = AVPlayerViewController()
    controller.showsPlaybackControls = true
    controller.allowsPictureInPicturePlayback = true
    controller.canStartPictureInPictureAutomaticallyFromInline = true
    controller.updatesNowPlayingInfoCenter = true
    controller.player = player
    return controller
  }

  func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
    if controller.player !== player { controller.player = player }
  }

  static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: ()) {
    controller.player = nil
  }
}

struct LandscapeContent: View {
  @ObservedObject var manager: PlayerViewModel
  let close: () -> Void
  @State private var showActions = true
  @State private var interaction = 0
  @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
  static let skipSeconds: Double = 15
  private let hideDelay: Duration = .seconds(4)

  var body: some View {
    ZStack {
      Color.black.ignoresSafeArea()
      NativeLandscapeVideo(player: manager.player)
        .ignoresSafeArea()
        .holdForDoubleSpeed(player: manager.player) {
          withArkAnimation { showActions.toggle() }
        }
      if let error = manager.playbackError {
        Text(error).foregroundStyle(.white).padding()
      }
    }
    .overlay(alignment: .top) {
      if showActions || voiceOver || manager.playbackError != nil {
        HStack(spacing: 6) {
          action("閉じる", "xmark", close)
          Divider().frame(height: 18).overlay(.white.opacity(0.4))
          action("15秒戻る", "gobackward.15") { skip(-Self.skipSeconds) }
          action("15秒進む", "goforward.15") { skip(Self.skipSeconds) }
        }
        .padding(.horizontal, 6)
        .background(.black.opacity(0.58), in: Capsule())
        .padding(.top, 8)
        .transition(.opacity)
        .task(id: interaction) {
          do {
            try await Task.sleep(for: hideDelay)
            try Task.checkCancellation()
            withArkAnimation { showActions = false }
          } catch { return }
        }
      }
    }
    .persistentSystemOverlays(.hidden)
    .statusBarHidden(true)
  }

  private func action(_ label: String, _ symbol: String, _ perform: @escaping () -> Void) -> some View {
    Button(action: perform) {
      Image(systemName: symbol).font(.title3.weight(.medium)).foregroundStyle(.white).minimumTapTarget()
    }.accessibilityLabel(label)
  }

  private func skip(_ offset: Double) {
    let time = manager.player.currentTime().seconds
    guard time.isFinite, manager.isReadyToPlay else { return }
    interaction += 1
    manager.seek(toSeconds: time + offset)
  }
}
