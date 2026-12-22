import SwiftUI
import AVKit
import MediaServerKit

struct SmartVideoPanView: View {
    let player: AVPlayer
    let videoSize: CGSize
    let scaleParam: Double
    
    var body: some View {
        if scaleParam > 0 {
            GeometryReader { geo in
                let viewAspect = geo.size.width / geo.size.height
                let videoAspect = videoSize.width > 0 && videoSize.height > 0 ? videoSize.width / videoSize.height : viewAspect
                
                let fillScale: CGFloat = {
                    if videoAspect > viewAspect {
                        return geo.size.height / (geo.size.width / videoAspect)
                    } else {
                        return geo.size.width / (geo.size.height * videoAspect)
                    }
                }()
                
                let finalScale: CGFloat = 1.0 + (fillScale - 1.0) * CGFloat(scaleParam)
                
                PlayerLayerView(player: player, videoGravity: .resizeAspect)
                    .scaleEffect(finalScale)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
            }
        } else {
            PlayerLayerView(player: player, videoGravity: .resizeAspect)
        }
    }
}

private struct FullVideoLaunchRequest: Identifiable {
    let id = UUID()
    let video: RemoteVideoInfo
    let startTime: Double
}

@MainActor
private protocol ShortsPlayback: ObservableObject {
  var player: AVPlayer { get }
  var serverAddress: String { get }
  var currentVideo: RemoteVideoInfo? { get }
  var clipStartTime: Double { get }
  var clipDuration: Double { get }
  var isLoading: Bool { get }
  var isPlaying: Bool { get }
  var progress: Double { get }
  var isScrubbing: Bool { get set }
  func start()
  func pause()
  func togglePlay()
  func shutdown()
  func fastSeek(to percent: Double)
  func seek(to percent: Double)
}

extension RemoteShortsViewModel: ShortsPlayback {}
extension RemoteShortsFavoritesViewModel: ShortsPlayback {}

private struct ShortsControls<Model: ShortsPlayback>: ViewModifier {
  @ObservedObject var model: Model
  let albums: [RemoteAlbumInfo]
  @ObservedObject private var likes = ShortsFavoritesManager.shared
  @EnvironmentObject private var downloads: TransferCenter
  @EnvironmentObject private var navigation: AppNavigationState
  @Environment(\.dismiss) private var dismiss
  @State private var details: RemoteVideoInfo?
  @State private var original: FullVideoLaunchRequest?
  @State private var resumeAfterDismiss = false

  func body(content: Content) -> some View {
    content
      .overlay(alignment: .topLeading) {
        Button {
          model.pause()
          if navigation.isShowingShorts { navigation.isShowingShorts = false } else { dismiss() }
        } label: {
          Image(systemName: "xmark").font(.headline).foregroundStyle(.white)
            .minimumTapTarget().background(.black.opacity(0.4), in: Circle())
        }.accessibilityLabel("閉じる").padding(.horizontal, 16)
      }
      .overlay(alignment: .bottom) {
        if let video = model.currentVideo {
          controls(for: video).disabled(model.isLoading)
        }
      }
      .onAppear { if model.currentVideo == nil { model.start() } }
      .onDisappear {
        // 本編から戻ったときに同じクリップの再生位置と時間監視を維持する．
        if original == nil && details == nil { model.shutdown() }
      }
      .sheet(item: $details, onDismiss: resumeIfNeeded) { video in
        VideoInfoSheetView(video: video, serverAddress: model.serverAddress, downloadManager: downloads)
      }
      .fullScreenCover(item: $original, onDismiss: resumeIfNeeded) { request in
        let video = request.video
        let album = albums.first { $0.id == video.parentAlbumID } ?? albums.first { $0.name == "ALL VIDEOS" }
        NavigationStack {
          RemoteVideoListView(serverName: album?.name ?? "動画", serverAddress: model.serverAddress,
                              albumID: album?.id ?? "HOME", allServerAlbums: albums,
                              initialVideoToPlay: video, initialStartTime: request.startTime,
                              isPresentedFromShorts: true)
        }
      }
  }

  private func controls(for video: RemoteVideoInfo) -> some View {
    let liked = likes.isFavorite(videoID: video.id, startTime: model.clipStartTime)
    let duration = max(0, min(model.clipDuration, video.duration - model.clipStartTime))
    return VStack(spacing: 0) {
      HStack(alignment: .bottom, spacing: 16) {
        // タイトルと日付は出さない（「詳細」を押したときだけ見る）。
        VStack(alignment: .leading, spacing: 6) {
          Text("\((model.progress * duration).mediaDurationText) / \(duration.mediaDurationText)")
            .font(.caption.weight(.medium)).monospacedDigit().shadow(radius: 3)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .allowsHitTesting(false)
        VStack(spacing: 14) {
          action("いいね", icon: liked ? "heart.fill" : "heart", color: liked ? .pink : .white) {
            toggleLike(video, duration: duration)
          }.accessibilityValue(liked ? "登録済み" : "未登録")
          action("本編へ", icon: "play.rectangle.fill") {
            let time = model.player.currentTime().seconds
            pauseForPresentation()
            original = FullVideoLaunchRequest(video: video, startTime: time.isFinite ? time : model.clipStartTime)
          }
          action("詳細", icon: "ellipsis") {
            pauseForPresentation()
            details = video
          }
        }
      }
      EfficientShortsSeekBar(progress: model.progress, onScrubUpdate: model.fastSeek,
                             onScrubEnd: model.seek, isScrubbing: $model.isScrubbing)
        .frame(height: ArkTheme.hitTarget)
    }
    .foregroundStyle(.white)
    .padding(.horizontal, 16)
    .background(LinearGradient(colors: [.clear, .black.opacity(0.78)], startPoint: .top, endPoint: .bottom)
      .ignoresSafeArea(edges: .bottom).allowsHitTesting(false))
  }

  private func action(_ label: String, icon: String, color: Color = .white, perform: @escaping () -> Void) -> some View {
    Button(action: perform) {
      VStack(spacing: 3) {
        Image(systemName: icon).font(.title2.weight(.semibold)).foregroundStyle(color)
          .minimumTapTarget().background(.black.opacity(0.38), in: Circle())
        Text(label).font(.caption.weight(.semibold)).shadow(radius: 2)
      }.contentShape(Rectangle())
    }.buttonStyle(PressableCardStyle())
  }

  private func toggleLike(_ video: RemoteVideoInfo, duration: Double) {
    Haptics.light()
    if let id = likes.getClipId(videoID: video.id, startTime: model.clipStartTime) {
      likes.removeClip(id: id)
      if model is RemoteShortsFavoritesViewModel && likes.clips.isEmpty { dismiss() }
    } else {
      likes.addClip(videoID: video.id, startTime: model.clipStartTime, endTime: model.clipStartTime + duration)
      if !FavoritesManager.shared.isFavorite(video.id) { FavoritesManager.shared.toggle(video.id) }
    }
  }

  private func pauseForPresentation() {
    resumeAfterDismiss = model.isPlaying
    model.pause()
  }

  private func resumeIfNeeded() {
    if resumeAfterDismiss && !model.isPlaying { model.togglePlay() }
    resumeAfterDismiss = false
  }
}

struct RemoteShortsPlayerView: View {
    @StateObject private var model: RemoteShortsViewModel
    @EnvironmentObject var appSettings: AppSettings
    @EnvironmentObject var navState: AppNavigationState

    let videos: [RemoteVideoInfo]
    let allServerAlbums: [RemoteAlbumInfo]
    let initialVideoToPlay: RemoteVideoInfo?
    let initialStartTime: Double?
    var onPlayStateChanged: ((Bool) -> Void)?

    init(videos: [RemoteVideoInfo], serverAddress: String, allServerAlbums: [RemoteAlbumInfo], initialVideoToPlay: RemoteVideoInfo? = nil, initialStartTime: Double? = nil, onPlayStateChanged: ((Bool) -> Void)? = nil) {
        _model = StateObject(wrappedValue: RemoteShortsViewModel(videos: videos, serverAddress: serverAddress, initialVideo: initialVideoToPlay, initialStartTime: initialStartTime))
        self.videos = videos
        self.allServerAlbums = allServerAlbums
        self.initialVideoToPlay = initialVideoToPlay
        self.initialStartTime = initialStartTime
        self.onPlayStateChanged = onPlayStateChanged
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if model.currentVideo == nil {
                ProgressView().tint(.white)
            } else {
                // 縦にめくる（前後の 1 枚を先に置き，指の速さを引き継いでめくる）。
                ShortsPagingContainer(
                    previous: model.previousPreviewVideo,
                    current: model.currentVideo,
                    next: model.nextPreviewVideo,
                    serverAddress: model.serverAddress,
                    fillsScreen: appSettings.shortsVideoFillScale >= 1,
                    isLoading: model.isLoading,
                    isScrubbing: model.isScrubbing,
                    onNext: { model.next() },
                    onPrevious: { model.previous() }
                ) {
                    currentShortsPage
                }
            }
        }
        .modifier(ShortsControls(model: model, albums: allServerAlbums))
        .toolbar(model.isPlaying ? .hidden : .visible, for: .tabBar)
        .onChange(of: model.isPlaying) { _, isPlaying in
            onPlayStateChanged?(isPlaying)
        }
        .onChange(of: videos) { _, newVideos in
            model.updateVideos(newVideos)
        }
        .onChange(of: navState.shortsJumpTrigger) { _, _ in
            if let target = navState.targetShortsVideo {
                model.jumpToVideo(target)
            }
        }
    }

    private var currentShortsPage: some View {
      ZStack {
        Group {
          if appSettings.shortsVideoFillScale >= 1 {
            PlayerLayerView(player: model.player, videoGravity: .resizeAspectFill)
          } else {
            SmartVideoPanView(player: model.player, videoSize: model.videoSize, scaleParam: appSettings.shortsVideoFillScale)
          }
        }
          .contentShape(Rectangle())
          .holdForDoubleSpeed(player: model.player) { model.togglePlay() }
        if model.isLoading, let video = model.currentVideo {
          ShortsPreviewPage(video: video, serverAddress: model.serverAddress, fillsScreen: appSettings.shortsVideoFillScale >= 1)
            .allowsHitTesting(false)
        } else if !model.isPlaying {
          Image(systemName: "play.fill").font(.largeTitle).foregroundStyle(.white).allowsHitTesting(false)
        }
      }
    }
}

// MARK: - お気に入りショート用プレイヤーモデル
// MARK: - お気に入りショート用プレイヤービュー
struct RemoteShortsFavoritesPlayerView: View {
    @StateObject private var model: RemoteShortsFavoritesViewModel
    @EnvironmentObject var appSettings: AppSettings

    @ObservedObject private var shortsFavorites = ShortsFavoritesManager.shared

    let allServerAlbums: [RemoteAlbumInfo]
    var onPlayStateChanged: ((Bool) -> Void)?

    init(videos: [RemoteVideoInfo], serverAddress: String, allServerAlbums: [RemoteAlbumInfo], initialIndex: Int = 0, onPlayStateChanged: ((Bool) -> Void)? = nil) {
        _model = StateObject(wrappedValue: RemoteShortsFavoritesViewModel(videos: videos, serverAddress: serverAddress, initialIndex: initialIndex))
        self.allServerAlbums = allServerAlbums
        self.onPlayStateChanged = onPlayStateChanged
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if model.currentVideo == nil {
                if shortsFavorites.clips.isEmpty {
                    VStack(spacing: 20) {
                        Image(systemName: "heart.slash")
                            .font(.system(size: 64))
                            .foregroundColor(.white.opacity(0.3))
                        Text("お気に入りショートはありません")
                            .font(.title3.weight(.medium))
                            .foregroundColor(.white.opacity(0.6))
                    }
                } else {
                    ProgressView().tint(.white)
                }
            } else {
                ShortsPagingContainer(
                    previous: model.previousPreviewVideo,
                    current: model.currentVideo,
                    next: model.nextPreviewVideo,
                    serverAddress: model.serverAddress,
                    fillsScreen: appSettings.shortsVideoFillScale >= 1,
                    isLoading: model.isLoading,
                    isScrubbing: model.isScrubbing,
                    onNext: { model.next() },
                    onPrevious: { model.previous() }
                ) {
                    currentFavoriteShortsPage
                }
            }
        }
        .modifier(ShortsControls(model: model, albums: allServerAlbums))
        .toolbar(model.isPlaying ? .hidden : .visible, for: .tabBar)
        .onChange(of: model.isPlaying) { _, isPlaying in
            onPlayStateChanged?(isPlaying)
        }
    }

    private var currentFavoriteShortsPage: some View {
        ZStack {
            SmartVideoPanView(player: model.player, videoSize: model.videoSize, scaleParam: appSettings.shortsVideoFillScale)
                .ignoresSafeArea()
                .holdForDoubleSpeed(player: model.player) { model.togglePlay() }

            // 読み込み中は，切り出した位置から動き出すまでサムネイルで覆う（元の動画の最初の画面を見せない）。
            if model.isLoading, let video = model.currentVideo {
                ShortsPreviewPage(video: video, serverAddress: model.serverAddress, fillsScreen: appSettings.shortsVideoFillScale >= 1)
                    .allowsHitTesting(false)
            } else if !model.isPlaying {
                Image(systemName: "play.fill")
                    .font(.system(size: 60))
                    .foregroundColor(.white.opacity(0.8))
                    .allowsHitTesting(false)
            }
        }
    }
}

struct EfficientShortsSeekBar: View {
    let progress: Double
    let onScrubUpdate: (Double) -> Void
    let onScrubEnd: (Double) -> Void
    @Binding var isScrubbing: Bool
    
    @State private var localProgress: Double = 0
    
    var body: some View {
        GeometryReader { geo in
            let displayProgress = isScrubbing ? localProgress : progress
            
            VStack(spacing: 0) {
                Spacer()
                Rectangle()
                    .fill(Color.white.opacity(0.3))
                    .frame(height: 6)
                    .overlay(
                        Rectangle()
                            .fill(Color.white)
                            .frame(width: geo.size.width * CGFloat(displayProgress), height: 6),
                        alignment: .leading
                    )
                Spacer()
            }
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if !isScrubbing {
                            isScrubbing = true
                        }
                        let percent = max(0, min(1, value.location.x / geo.size.width))
                        localProgress = percent
                        onScrubUpdate(percent)
                    }
                    .onEnded { value in
                        let percent = max(0, min(1, value.location.x / geo.size.width))
                        onScrubEnd(percent)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                            isScrubbing = false
                        }
                    }
            )
        }
    }
}
