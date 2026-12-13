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
  @EnvironmentObject private var downloads: DownloadManager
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
        VStack(alignment: .leading, spacing: 6) {
          Text(video.filename.cleanVideoTitle)
            .font(.headline).lineLimit(2).shadow(radius: 3)
          Text(video.importDate, style: .date).font(.caption).foregroundStyle(.white.opacity(0.85))
          Text("\((model.progress * duration).mediaDurationText) / \(duration.mediaDurationText)")
            .font(.caption.weight(.medium)).monospacedDigit()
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
    
    @State private var pageDragOffset: CGFloat = 0
    @State private var isPageTransitioning = false
    @State private var transitionCoverVideo: RemoteVideoInfo?
    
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
                GeometryReader { geo in
                    ZStack {
                        shortsAdjacentPreviewPages(pageHeight: geo.size.height)
                        currentShortsPage
                            .offset(y: pageDragOffset)
                        if let transitionCoverVideo {
                            ShortsPreviewPage(video: transitionCoverVideo, serverAddress: model.serverAddress)
                                .allowsHitTesting(false)
                                .transition(.opacity)
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                }
                .ignoresSafeArea()
            }
        }
        // Vertical swipe to change video
        .gesture(
            DragGesture()
                .onChanged { value in
                    updatePageDrag(value)
                }
                .onEnded { value in
                    finishPageDrag(value)
                }
        )
        .modifier(ShortsControls(model: model, albums: allServerAlbums))
        .toolbar(model.isPlaying ? .hidden : .visible, for: .tabBar)
        .onChange(of: model.isPlaying) { _, isPlaying in
            onPlayStateChanged?(isPlaying)
        }
        .onChange(of: model.isLoading) { _, isLoading in
            if !isLoading {
                hideTransitionCoverSoon()
            }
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
          .holdForDoubleSpeed(player: model.player) { if !isPageTransitioning { model.togglePlay() } }
        if model.isLoading, let video = model.currentVideo {
          ShortsPreviewPage(video: video, serverAddress: model.serverAddress)
            .allowsHitTesting(false)
        } else if !model.isPlaying {
          Image(systemName: "play.fill").font(.largeTitle).foregroundStyle(.white).allowsHitTesting(false)
        }
      }
    }

    @ViewBuilder
    private func shortsAdjacentPreviewPages(pageHeight: CGFloat) -> some View {
        if pageDragOffset > 0, let previous = model.previousPreviewVideo {
            ShortsPreviewPage(video: previous, serverAddress: model.serverAddress)
                .offset(y: pageDragOffset - pageHeight)
        }
        if pageDragOffset < 0, let next = model.nextPreviewVideo {
            ShortsPreviewPage(video: next, serverAddress: model.serverAddress)
                .offset(y: pageDragOffset + pageHeight)
        }
    }

    private func updatePageDrag(_ value: DragGesture.Value) {
        guard !model.isScrubbing, !isPageTransitioning else { return }
        guard abs(value.translation.height) > abs(value.translation.width) else { return }
        pageDragOffset = value.translation.height
    }

    private func finishPageDrag(_ value: DragGesture.Value) {
        guard !model.isScrubbing, !isPageTransitioning else {
            resetPageDrag()
            return
        }
        let threshold: CGFloat = 70
        let predictedHeight = value.predictedEndTranslation.height
        let predictedWidth = value.predictedEndTranslation.width
        guard abs(predictedHeight) > abs(predictedWidth) else {
            resetPageDrag()
            return
        }
        if predictedHeight < -threshold {
            completePageTransition(toNext: true)
        } else if predictedHeight > threshold {
            completePageTransition(toNext: false)
        } else {
            resetPageDrag()
        }
    }

    private func completePageTransition(toNext: Bool) {
        isPageTransitioning = true
        let target = toNext ? -UIScreen.main.bounds.height : UIScreen.main.bounds.height
        withArkAnimation(ArkMotion.snappy) {
            pageDragOffset = target
        }
        let coverVideo = toNext ? model.nextPreviewVideo : model.previousPreviewVideo
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            transitionCoverVideo = coverVideo
            if toNext {
                model.next()
            } else {
                model.previous()
            }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                pageDragOffset = 0
            }
            isPageTransitioning = false
            hideTransitionCoverSoon()
        }
    }

    private func resetPageDrag() {
        withArkAnimation(ArkMotion.snappy) {
            pageDragOffset = 0
        }
    }

    private func hideTransitionCoverSoon() {
        guard transitionCoverVideo != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            guard !model.isLoading else { return }
            withArkAnimation(ArkMotion.standard) {
                transitionCoverVideo = nil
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
    @State private var pageDragOffset: CGFloat = 0
    @State private var isPageTransitioning = false
    @State private var transitionCoverVideo: RemoteVideoInfo?
    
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
                GeometryReader { geo in
                    ZStack {
                        shortsAdjacentPreviewPages(pageHeight: geo.size.height)
                        currentFavoriteShortsPage
                            .offset(y: pageDragOffset)
                        if let transitionCoverVideo {
                            ShortsPreviewPage(video: transitionCoverVideo, serverAddress: model.serverAddress)
                                .allowsHitTesting(false)
                                .transition(.opacity)
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                }
                .ignoresSafeArea()
            }
        }
        // Vertical swipe to change video
        .gesture(
            DragGesture()
                .onChanged { value in
                    updatePageDrag(value)
                }
                .onEnded { value in
                    finishPageDrag(value)
                }
        )
        .modifier(ShortsControls(model: model, albums: allServerAlbums))
        .toolbar(model.isPlaying ? .hidden : .visible, for: .tabBar)
        .onChange(of: model.isPlaying) { _, isPlaying in
            onPlayStateChanged?(isPlaying)
        }
        .onChange(of: model.isLoading) { _, isLoading in
            if !isLoading {
                hideTransitionCoverSoon()
            }
        }
    }

    private var currentFavoriteShortsPage: some View {
        ZStack {
            SmartVideoPanView(player: model.player, videoSize: model.videoSize, scaleParam: appSettings.shortsVideoFillScale)
                .ignoresSafeArea()
                .holdForDoubleSpeed(player: model.player) {
                    guard !isPageTransitioning else { return }
                    model.togglePlay()
                }
            
            if model.isLoading {
                ProgressView().tint(.white).scaleEffect(1.5)
            }
            
            if !model.isPlaying {
                Image(systemName: "play.fill")
                    .font(.system(size: 60))
                    .foregroundColor(.white.opacity(0.8))
                    .allowsHitTesting(false)
            }

        }
    }

    @ViewBuilder
    private func shortsAdjacentPreviewPages(pageHeight: CGFloat) -> some View {
        if pageDragOffset > 0, let previous = model.previousPreviewVideo {
            ShortsPreviewPage(video: previous, serverAddress: model.serverAddress)
                .offset(y: pageDragOffset - pageHeight)
        }
        if pageDragOffset < 0, let next = model.nextPreviewVideo {
            ShortsPreviewPage(video: next, serverAddress: model.serverAddress)
                .offset(y: pageDragOffset + pageHeight)
        }
    }

    private func updatePageDrag(_ value: DragGesture.Value) {
        guard !model.isScrubbing, !isPageTransitioning else { return }
        guard abs(value.translation.height) > abs(value.translation.width) else { return }
        pageDragOffset = value.translation.height
    }

    private func finishPageDrag(_ value: DragGesture.Value) {
        guard !model.isScrubbing, !isPageTransitioning else {
            resetPageDrag()
            return
        }
        let threshold: CGFloat = 70
        let predictedHeight = value.predictedEndTranslation.height
        let predictedWidth = value.predictedEndTranslation.width
        guard abs(predictedHeight) > abs(predictedWidth) else {
            resetPageDrag()
            return
        }
        if predictedHeight < -threshold {
            completePageTransition(toNext: true)
        } else if predictedHeight > threshold {
            completePageTransition(toNext: false)
        } else {
            resetPageDrag()
        }
    }

    private func completePageTransition(toNext: Bool) {
        isPageTransitioning = true
        let target = toNext ? -UIScreen.main.bounds.height : UIScreen.main.bounds.height
        withArkAnimation(ArkMotion.snappy) {
            pageDragOffset = target
        }
        let coverVideo = toNext ? model.nextPreviewVideo : model.previousPreviewVideo
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            transitionCoverVideo = coverVideo
            if toNext {
                model.next()
            } else {
                model.previous()
            }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                pageDragOffset = 0
            }
            isPageTransitioning = false
            hideTransitionCoverSoon()
        }
    }

    private func resetPageDrag() {
        withArkAnimation(ArkMotion.snappy) {
            pageDragOffset = 0
        }
    }

    private func hideTransitionCoverSoon() {
        guard transitionCoverVideo != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            guard !model.isLoading else { return }
            withArkAnimation(ArkMotion.standard) {
                transitionCoverVideo = nil
            }
        }
    }
}

struct ShortsPreviewPage: View {
    let video: RemoteVideoInfo
    let serverAddress: String

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            AsyncImage(url: ServerAuth.mediaURL(address: serverAddress, path: "/thumbnail/\(video.id)", query: [URLQueryItem(name: "original", value: "true")])) { phase in
                switch phase {
                case .success(let image):
                    image
                        .resizable()
                        .scaledToFit()
                        .ignoresSafeArea()
                case .failure:
                    Image(systemName: "film")
                        .font(.system(size: 60, weight: .light))
                        .foregroundColor(.white.opacity(0.35))
                default:
                    ProgressView()
                        .tint(.white)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            LinearGradient(
                colors: [.black.opacity(0.12), .black.opacity(0.72)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            VStack {
                Spacer()
                HStack(alignment: .bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(video.filename.cleanVideoTitle)
                            .font(.headline)
                            .foregroundColor(.white)
                            .lineLimit(2)
                            .shadow(radius: 2)
                        Text(video.importDate, style: .date)
                            .font(.caption)
                            .foregroundColor(.white.opacity(0.8))
                            .shadow(radius: 2)
                    }
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 68)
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
