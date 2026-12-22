import SwiftUI
import MediaServerKit
import AVKit
import UIKit
import Photos
import PhotosUI
import UniformTypeIdentifiers
#if canImport(AppKit)
import AppKit
#endif

private enum RepeatMode { case off, all, one }

struct DraggablePlayerView: View {
    let videos: [RemoteVideoInfo]
    let serverAddress: String

    @Binding var videoToPlay: RemoteVideoInfo?
    @Binding var playingVideoID: String?
    @Binding var isMinimized: Bool
    let initialStartTime: Double?
    var isPresentedFromShorts: Bool = false
    @Environment(\.dismiss) private var dismiss
    @State private var currentIndex: Int
    @StateObject private var playerManager: PlayerViewModel
    @ObservedObject private var favorites = FavoritesManager.shared
    @State private var dragOffset: CGSize = .zero
    @State private var isChangingVideo = false
    @State private var showSameAlbumOnly: Bool = false
    @State private var selectedQuality: String = "original"
    
    @State private var showTitlePopup: Bool = false

    @State private var isPreparingQuality: Bool = false
    @State private var prepareProgress: Double = 0
    @State private var prepareTask: Task<Void, Never>? = nil


    @State private var isContinuous: Bool = true
    @State private var isShuffle: Bool = false
    @State private var repeatMode: RepeatMode = .off
    @State private var isSlideshow: Bool = false
    @AppStorage("slideshowClipDuration") private var slideshowClipDuration: Double = 10
    @State private var slideshowTask: Task<Void, Never>? = nil

    @EnvironmentObject var appSettings: AppSettings
    @EnvironmentObject var navState: AppNavigationState
    @EnvironmentObject var remoteControlViewModel: RemoteControlViewModel
    /// 「Macで続きを再生」の送信と失敗の表示（HR0101/ArkServer#153）。
    @StateObject private var macPlayback = MacPlaybackController()
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    private let accentGlowColor = Color.appGold

    init(videos: [RemoteVideoInfo], initialIndex: Int, serverAddress: String, videoToPlay: Binding<RemoteVideoInfo?>, playingVideoID: Binding<String?>, isMinimized: Binding<Bool>, initialStartTime: Double? = nil, isPresentedFromShorts: Bool = false) {
        self.videos = videos
        self._currentIndex = State(initialValue: initialIndex)
        self.serverAddress = serverAddress
        self._videoToPlay = videoToPlay
        self._playingVideoID = playingVideoID
        self._isMinimized = isMinimized
        self.initialStartTime = initialStartTime
        self.isPresentedFromShorts = isPresentedFromShorts
        self._showSameAlbumOnly = State(initialValue: UserDefaults.standard.bool(forKey: "showSameAlbumOnlyDefault"))
        
        let initialVideo = videos[initialIndex]
        let url = ServerAuth.mediaURL(address: serverAddress, path: "/video/\(initialVideo.id)") ?? URL(string: "\(serverAddress)/video/\(initialVideo.id)")!
        let storedStartTime = FeedPlaybackManager.shared.times[initialVideo.id]
        let syncedStartTime = PlaybackSyncService.shared.resumeTime(videoID: initialVideo.id)
        let startAt = [initialStartTime, syncedStartTime, storedStartTime]
            .compactMap { $0 }
            .first(where: { $0.isFinite }) ?? 0.0
        self._playerManager = StateObject(wrappedValue: PlayerViewModel(videoURL: url, serverAddress: serverAddress, startAt: startAt))
    }
    
    var body: some View {
        GeometryReader { geo in
            ZStack {
                if isMinimized {
                    miniPlayerBody(width: geo.size.width, height: geo.size.height)
                } else {
                    if geo.size.width <= geo.size.height {
                        portraitBody(width: geo.size.width, height: geo.size.height)
                    } else {
                        LandscapePlayer(manager: playerManager, close: closePlayer)
                    }
                    keyboardShortcutButtons
                }
            }
        }
        .overlay {
            if showTitlePopup {
                titlePopupOverlay
            }
        }
        .background(
            (isMinimized ? Color.clear : Color.black.opacity(max(0, 1.0 - Double(max(0, dragOffset.height)) / 300.0)))
                .ignoresSafeArea()
        )
        .onAppear {
            playerManager.onEnded = { handlePlaybackEnded() }
            syncCurrentIndexWithPlayingVideo()
        }
        .onChange(of: videos) { _, _ in
            syncCurrentIndexWithPlayingVideo()
        }
        .onChange(of: playingVideoID) { _, _ in
            syncCurrentIndexWithPlayingVideo()
        }
        .onReceive(playerManager.$isReadyToPlay) { ready in
            if ready { isChangingVideo = false }
            if ready && isSlideshow { scheduleSlideshowAdvance() }
        }
        .onReceive(playerManager.$currentTime) { currentTime in
            guard videos.indices.contains(currentIndex), !isSlideshow, !isChangingVideo else { return }
            PlaybackSyncService.shared.recordProgress(
                videoID: videos[currentIndex].id,
                time: currentTime
            )
        }
        .onDisappear {
            slideshowTask?.cancel()
            prepareTask?.cancel()
            saveCurrentProgress()
            cleanupProxies()
            playerManager.shutdown()
        }
        .persistentSystemOverlays(.hidden)
        .macPlaybackFeedback(macPlayback) { failure in
            Task { await macPlayback.retry(failure, remote: remoteControlViewModel, onOpened: handOffToMac) }
        }
    }

    private func closePlayer() {
      playerManager.shutdown()
      videoToPlay = nil
      if isPresentedFromShorts { dismiss() }
    }

    /// 物理キーボード（iPad/Mac）用のショートカット。0サイズで常駐させる。
    private var keyboardShortcutButtons: some View {
        Group {
            Button("") { togglePlayPause() }.keyboardShortcut(.space, modifiers: [])
            Button("") { togglePlayPause() }.keyboardShortcut("k", modifiers: [])
            Button("") { seek(forward: true) }.keyboardShortcut(.rightArrow, modifiers: [])
            Button("") { seek(forward: true) }.keyboardShortcut("l", modifiers: [])
            Button("") { seek(forward: false) }.keyboardShortcut(.leftArrow, modifiers: [])
            Button("") { seek(forward: false) }.keyboardShortcut("j", modifiers: [])
            Button("") { adjustVolume(up: true) }.keyboardShortcut(.upArrow, modifiers: [])
            Button("") { adjustVolume(up: false) }.keyboardShortcut(.downArrow, modifiers: [])
            Button("") { toggleMute() }.keyboardShortcut("m", modifiers: [])
            Button("") { toggleFullScreen() }.keyboardShortcut("f", modifiers: [])
            Button("") { changeVideo(offset: -1) }.keyboardShortcut(.leftArrow, modifiers: .shift)
            Button("") { changeVideo(offset: 1) }.keyboardShortcut(.rightArrow, modifiers: .shift)
            Button("") { videoToPlay = nil }.keyboardShortcut(.escape, modifiers: [])
        }
        .opacity(0)
        .frame(width: 0, height: 0)
    }

    /// 画質変換中のローディングオーバーレイ（縦・横で共用）
    @ViewBuilder
    private var preparingOverlay: some View {
        ZStack {
            Color.black.opacity(0.55).edgesIgnoringSafeArea(.all)
            VStack(spacing: 14) {
                ProgressView().scaleEffect(1.3).tint(.white)
                Text("1080pに変換中…").foregroundColor(.white).font(.headline)
                Text("\(Int(prepareProgress * 100))%")
                    .foregroundColor(.white.opacity(0.85))
                    .font(.subheadline.monospacedDigit())
                Button("キャンセル") {
                    prepareTask?.cancel()
                    isPreparingQuality = false
                    selectedQuality = "original"
                }
                .foregroundColor(Color.appIcon)
                .padding(.top, 4)
            }
            .padding(28)
            .glassCard()
        }
        .transition(.opacity)
    }
    
    private var titlePopupOverlay: some View {
        ZStack {
            Color.black.opacity(0.6)
                .ignoresSafeArea()
                .onTapGesture {
                    withArkAnimation { showTitlePopup = false }
                }
            
            VStack(spacing: 20) {
                Text("動画タイトル")
                    .font(.headline)
                    .foregroundColor(.primary)
                
                ScrollView {
                    if videos.indices.contains(currentIndex) {
                        Text(videos[currentIndex].filename.cleanVideoTitle)
                            .font(.body)
                            .foregroundColor(.primary)
                            .textSelection(.enabled)
                            .multilineTextAlignment(.leading)
                            .padding()
                    }
                }
                .frame(maxHeight: 150)
                .background(ArkTheme.control)
                .cornerRadius(8)
                
                HStack(spacing: 20) {
                    Button(action: {
                        if videos.indices.contains(currentIndex) {
                            UIPasteboard.general.string = videos[currentIndex].filename.cleanVideoTitle
                        }
                        withArkAnimation { showTitlePopup = false }
                    }) {
                        Text("タイトルをコピー")
                            .font(.subheadline.weight(.bold))
                            .padding(.horizontal, 20)
                            .padding(.vertical, 12)
                            .background(accentGlowColor)
                            .foregroundColor(.primary)
                            .cornerRadius(8)
                    }
                    
                    Button(action: {
                        withArkAnimation { showTitlePopup = false }
                    }) {
                        Text("閉じる")
                            .font(.subheadline.weight(.bold))
                            .padding(.horizontal, 20)
                            .padding(.vertical, 12)
                            .background(ArkTheme.controlSelected)
                            .foregroundColor(.primary)
                            .cornerRadius(8)
                    }
                }
            }
            .padding(24)
            .background(Color.appDarkSurface)
            .cornerRadius(16)
            .padding(30)
        }
        .zIndex(1000)
    }

    private func portraitBody(width: CGFloat, height: CGFloat) -> some View {
      let panelHeight: CGFloat = 157
      let videoHeight = min(width * 9 / 16, height * 0.55)
      return VStack(spacing: 0) {
        VideoStage(manager: playerManager, source: .remote(serverAddress, videos[currentIndex].id), close: closePlayer)
          .frame(height: videoHeight + panelHeight)
          .overlay { if isPreparingQuality { preparingOverlay } }
        upNextList(availableWidth: width)
      }
      .background(ArkTheme.canvas)
    }

    // MARK: - Mini Player
    private func miniPlayerBody(width: CGFloat, height: CGFloat) -> some View {
        let miniWidth: CGFloat = 160
        let miniHeight = miniWidth * 9.0 / 16.0
        
        return ZStack {
            Color.black
            PlayerLayerView(player: playerManager.player)
                .allowsHitTesting(false)
            
            // Close button overlay
            VStack {
                HStack {
                    Spacer()
                    Button(action: {
                        playerManager.shutdown()
                        videoToPlay = nil
                    }) {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(.white)
                            .padding(6)
                            .background(Color.black.opacity(0.4).clipShape(Circle()))
                    }
                    .padding(4)
                }
                Spacer()
            }
        }
        .frame(width: miniWidth, height: miniHeight)
        .cornerRadius(8)
        .shadow(color: .black.opacity(0.3), radius: 10, x: 0, y: 5)
        // Position at bottom-right, keeping safe area in mind
        .position(x: width - miniWidth/2 - 16, y: height - miniHeight/2 - 100)
        .onTapGesture {
            withArkAnimation(ArkMotion.snappy) {
                isMinimized = false
            }
        }
        .gesture(
            DragGesture()
                .onEnded { value in
                    if value.translation.width > 50 || value.translation.height > 50 || value.translation.width < -50 {
                        playerManager.shutdown()
                        withArkAnimation { videoToPlay = nil }
                    }
                }
        )
    }

    /// iPad 等の幅広端末ではグリッド、iPhone 等ではリスト表示で「次の動画」を表示
    private func upNextList(availableWidth: CGFloat) -> some View {
        let useGrid: Bool
        switch appSettings.upNextDisplayStyle {
        case 1: useGrid = false // List
        case 2: useGrid = true  // Grid
        default: useGrid = horizontalSizeClass == .regular && availableWidth > 500 // Auto
        }
        
        let hasMultipleAlbums = Set(videos.compactMap { $0.parentAlbumID }).count > 1
        let currentAlbumID = videos[currentIndex].parentAlbumID
        let displayVideos = (hasMultipleAlbums && showSameAlbumOnly) ? videos.filter { $0.parentAlbumID == currentAlbumID } : videos

        return ScrollViewReader { (proxy: ScrollViewProxy) in
            ScrollView {
                LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                    // スクロールして消える部分（上部）
                    topBar(compact: true, isOverlay: false)
                        .background(Color.appDarkSurface)
                        .id("topBar")

                    Section {
                        // リストと一緒にスクロールする下部コントロール（シャッフル等）
                        playbackTogglesRow(compact: true)
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 14)
                            .padding(.bottom, 16)
                            .background(Color.appDarkSurface)

                        // ヘッダー行
                        HStack {
                            Text("再生中・他の動画")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(Color.secondary)
                            Spacer()
                            Text("\(displayVideos.count)本")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Color.secondary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        
                        if hasMultipleAlbums {
                            Picker("表示フィルター", selection: $showSameAlbumOnly) {
                                Text("すべての動画").tag(false)
                                Text("同じアルバム").tag(true)
                            }
                            .pickerStyle(SegmentedPickerStyle())
                            .padding(.horizontal, 14)
                            .padding(.bottom, 12)
                        }

                        if useGrid {
                            // iPadなど横幅の広い端末ではグリッド表示
                            let gridColumns = Array(repeating: GridItem(.flexible(), spacing: 2, alignment: .top), count: upNextGridColumnCount(width: availableWidth))
                            LazyVGrid(columns: gridColumns, spacing: 12) {
                                ForEach(displayVideos, id: \.id) { video in
                                    let index = videos.firstIndex(where: { $0.id == video.id }) ?? 0
                                    Button { selectFromList(index) } label: {
                                        upNextGridCell(index: index, video: video)
                                    }
                                    .buttonStyle(.plain)
                                    .id(index)
                                }
                            }
                            .padding(.horizontal, 0)
                        } else {
                            // iPhone等ではリスト表示
                            LazyVStack(spacing: 0) {
                                ForEach(displayVideos, id: \.id) { video in
                                    let index = videos.firstIndex(where: { $0.id == video.id }) ?? 0
                                    Button { selectFromList(index) } label: {
                                        upNextRow(index: index, video: video)
                                    }
                                    .buttonStyle(.plain)
                                    .id(index)
                                }
                            }
                        }

                        Spacer().frame(height: 32)
                    }
                }
            }
            .scrollIndicators(.hidden)
            .onChange(of: currentIndex) { _, _ in
                withArkAnimation(ArkMotion.standard) { proxy.scrollTo("topBar", anchor: .top) }
            }
            .onAppear {
                proxy.scrollTo("topBar", anchor: .top)
            }
        }
    }

    /// 画面幅に応じたグリッド列数を計算
    private func upNextGridColumnCount(width: CGFloat) -> Int {
        if width > 1100 { return 5 }
        if width > 900  { return 4 }
        if width > 600  { return 3 }
        return 2
    }

    /// iPad用のグリッドセル（サムネ＋タイトル＋バッジ）
    private func upNextGridCell(index: Int, video: RemoteVideoInfo) -> some View {
        let isCurrent = index == currentIndex
        return VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .bottomTrailing) {
                AsyncImage(url: ServerAuth.mediaURL(address: serverAddress, path: "/thumbnail/\(video.id)")) { phase in
                    switch phase {
                    case .success(let image):
                        Color.clear.overlay(
                            image.resizable().scaledToFill()
                        )
                    case .failure:
                        ZStack { Color.appDarkSurface; Image(systemName: "film").foregroundStyle(Color.secondary) }
                    default:
                        Color.appDarkSurface
                    }
                }
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    if isCurrent {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.appGold, lineWidth: 2.5)
                    }
                }

                if video.duration > 0 {
                    Text(video.duration.mediaDurationText)
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.78))
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .padding(6)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(video.filename.cleanVideoTitle)
                    .font(.caption.weight(isCurrent ? .bold : .medium))
                    .foregroundStyle(ArkTheme.ink)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                HStack(spacing: 4) {
                    if isCurrent {
                        HStack(spacing: 3) {
                            Image(systemName: "play.fill").font(.system(size: 8))
                            Text("再生中")
                        }
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(Color.appIcon)
                    }
                    if favorites.isFavorite(video.id) {
                        Image(systemName: "heart.fill").font(.system(size: 10)).foregroundStyle(.appHeart)
                    }
                }
            }
            .padding(.horizontal, 4)
        }
        .padding(6)
        .background(isCurrent ? ArkTheme.controlSelected : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(Rectangle())
    }

    /// iPhone用のリスト行
    private func upNextRow(index: Int, video: RemoteVideoInfo) -> some View {
        let isCurrent = index == currentIndex
        return HStack(alignment: .top, spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                AsyncImage(url: ServerAuth.mediaURL(address: serverAddress, path: "/thumbnail/\(video.id)")) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().aspectRatio(contentMode: .fill)
                    case .failure:
                        ZStack { Color.appDarkSurface; Image(systemName: "film").foregroundStyle(Color.secondary) }
                    default:
                        Color.appDarkSurface
                    }
                }
                .frame(width: 136, height: 76)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    if isCurrent {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.appGold, lineWidth: 2)
                    }
                }

                if video.duration > 0 {
                    Text(video.duration.mediaDurationText)
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.78))
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .padding(5)
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(video.filename.cleanVideoTitle)
                    .font(.subheadline.weight(isCurrent ? .bold : .medium))
                    .foregroundStyle(ArkTheme.ink)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                if isCurrent {
                    HStack(spacing: 3) {
                        Image(systemName: "play.fill").font(.system(size: 9))
                        Text("再生中")
                    }
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(Color.appIcon)
                } else if favorites.isFavorite(video.id) {
                    Image(systemName: "heart.fill").font(.caption2).foregroundStyle(.appHeart)
                }
            }
            .padding(.top, 2)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(isCurrent ? ArkTheme.controlSelected : Color.clear)
        .contentShape(Rectangle())
    }
    
    // MARK: - Video Segments Bar
    @ViewBuilder
    private func selectFromList(_ index: Int) {
        guard index != currentIndex else {
            togglePlayPause()
            return
        }
        goTo(index: index)
    }

    // MARK: - カスタムコントロール UI

    /// 上部バー: 閉じる / タイトル / 画質 / お気に入り
    private func topBar(compact: Bool, isOverlay: Bool = true) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Text(videos[currentIndex].filename.cleanVideoTitle)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)

                .textSelection(.enabled)
                .onTapGesture {
                    withArkAnimation { showTitlePopup = true }
                }

            Spacer(minLength: 8)

            Menu {
                Button(action: { changeQuality("original") }) { if selectedQuality == "original" { Label("オリジナル", systemImage: "checkmark") } else { Text("オリジナル") } }
                Button(action: { changeQuality("1080p") }) { if selectedQuality == "1080p" { Label("1080p (軽量・変換)", systemImage: "checkmark") } else { Text("1080p (軽量・変換)") } }
                Divider()
                Button(action: tossToMac) { Label("Macで続きを再生", systemImage: "display.and.arrow.down") }
                    .disabled(macPlayback.isOpening)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                    Text(qualityLabel(selectedQuality)).font(.caption.weight(.bold))
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(ArkTheme.control)
                .clipShape(Capsule())
                .minimumTapTarget()
            }

            Button(action: toggleFavorite) {
                let fav = favorites.isFavorite(videos[currentIndex].id)
                Image(systemName: fav ? "heart.fill" : "heart")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(fav ? .appHeart : .primary)
                    .symbolEffect(.bounce, value: fav)
                    .frame(width: 34, height: 34)
                    .background(ArkTheme.control)
                    .clipShape(Circle())
                    .minimumTapTarget()
            }
        }
        .padding(.horizontal, compact ? 12 : 16)
        .padding(.top, compact ? (isOverlay ? 10 : 12) : 58)
        .padding(.bottom, compact ? (isOverlay ? 14 : 4) : 36)
        .background {
            if isOverlay {
                AppTheme.topScrim.allowsHitTesting(false)
            }
        }
    }

    private func playbackTogglesRow(compact: Bool) -> some View {
        HStack(spacing: compact ? 18 : 26) {
            controlToggle(icon: "shuffle", active: isShuffle) { isShuffle.toggle() }
            controlToggle(icon: repeatMode == .one ? "repeat.1" : "repeat", active: repeatMode != .off) { cycleRepeatMode() }
            controlToggle(icon: "infinity", active: isContinuous) { isContinuous.toggle() }
            Menu {
                Button(isSlideshow ? "スライドショーを停止" : "スライドショーを開始") { toggleSlideshow() }
                Picker("1本あたりの秒数", selection: $slideshowClipDuration) {
                    Text("5秒").tag(5.0)
                    Text("10秒").tag(10.0)
                    Text("15秒").tag(15.0)
                    Text("30秒").tag(30.0)
                    Text("60秒").tag(60.0)
                }
            } label: {
                Image(systemName: "play.square.stack")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isSlideshow ? Color.appOnAccent : ArkTheme.ink)
                    .frame(width: 40, height: 40)
                    .background(isSlideshow ? AnyShapeStyle(ArkTheme.accent) : AnyShapeStyle(ArkTheme.control))
                    .clipShape(Circle())
                    .minimumTapTarget()
            }
        }
    }

    private func controlToggle(icon: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: { Haptics.soft(); action() }) {
            Image(systemName: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(active ? Color.appOnAccent : ArkTheme.ink)
                .frame(width: 40, height: 40)
                .background(active ? AnyShapeStyle(ArkTheme.accent) : AnyShapeStyle(ArkTheme.control))
                .clipShape(Circle())
                .minimumTapTarget()
        }
    }

    // MARK: - コントロール操作ヘルパー

    private func togglePlayPause() {
        if playerManager.isPlaying {
            playerManager.player.pause()
        } else {
            playerManager.player.play()
        }
    }
    
    private func seek(forward: Bool) {
        let currentTime = playerManager.player.currentTime()
        let delta = CMTime(seconds: forward ? 10 : -10, preferredTimescale: 600)
        let newTime = CMTimeAdd(currentTime, delta)
        playerManager.player.seek(to: newTime)
    }
    
    private func adjustVolume(up: Bool) {
        let currentVolume = playerManager.player.volume
        let newVolume = max(0.0, min(1.0, Double(currentVolume) + (up ? 0.1 : -0.1)))
        playerManager.player.volume = Float(newVolume)
    }
    
    private func toggleMute() {
        playerManager.player.isMuted.toggle()
    }
    
    private func toggleFullScreen() {
        #if canImport(AppKit)
        if let window = NSApplication.shared.windows.first(where: { $0.isKeyWindow }) {
            window.toggleFullScreen(nil)
        }
        #endif
    }
    
    private func qualityLabel(_ q: String) -> String { switch q { case "1080p": return "1080p"; case "540p": return "540p"; default: return "標準" } }
    
    private func changeQuality(_ q: String) {
        selectedQuality = q
        let currentVideo = videos[currentIndex]

        if q == "original" {
            prepareTask?.cancel()
            isPreparingQuality = false
            if let newURL = ServerAuth.mediaURL(address: serverAddress, path: "/video/\(currentVideo.id)") {
                playerManager.changeQuality(to: newURL)
            }
            return
        }

        prepareTask?.cancel()
        prepareProgress = 0
        withArkAnimation { isPreparingQuality = true }
        prepareTask = Task { await prepareAndSwitch(video: currentVideo, quality: q) }
    }

    @MainActor
    private func prepareAndSwitch(video: RemoteVideoInfo, quality: String) async {
        guard let prepareURL = ServerAuth.mediaURL(
            address: serverAddress,
            path: "/video/\(video.id)/prepare",
            query: [URLQueryItem(name: "q", value: quality)]
        ) else {
            withArkAnimation { isPreparingQuality = false }
            return
        }
        let req = ServerAuth.request(prepareURL, address: serverAddress)
        struct PrepareResp: Codable { let state: String; let progress: Double }

        for _ in 0..<600 {
            if Task.isCancelled { return }
            do {
                let (data, _) = try await URLSession.shared.data(for: req)
                if let resp = try? JSONDecoder().decode(PrepareResp.self, from: data) {
                    prepareProgress = resp.progress
                    if resp.state == "ready" {
                        // 待っている間に別画質/別動画へ切り替わっていない場合のみ反映
                        if selectedQuality == quality, video.id == videos[currentIndex].id,
                           let url = ServerAuth.mediaURL(address: serverAddress, path: "/video/\(video.id)", query: [URLQueryItem(name: "q", value: quality)]) {
                            playerManager.changeQuality(to: url)
                        }
                        withArkAnimation { isPreparingQuality = false }
                        return
                    }
                }
            } catch {
                withArkAnimation { isPreparingQuality = false }
                selectedQuality = "original"
                return
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        withArkAnimation { isPreparingQuality = false }
        selectedQuality = "original"
    }

    private func cleanupProxies() {
        guard videos.indices.contains(currentIndex) else { return }
        let video = videos[currentIndex]
        guard let url = ServerAuth.mediaURL(address: serverAddress, path: "/video/\(video.id)/proxy") else { return }
        let req = ServerAuth.request(url, address: serverAddress, method: "DELETE")
        Task { _ = try? await URLSession.shared.data(for: req) }
    }

    private func syncCurrentIndexWithPlayingVideo() {
        guard !videos.isEmpty else { return }
        if let targetID = playingVideoID ?? videoToPlay?.id,
           let resolvedIndex = videos.firstIndex(where: { $0.id == targetID }) {
            if currentIndex != resolvedIndex {
                currentIndex = resolvedIndex
            }
        } else if !videos.indices.contains(currentIndex) {
            currentIndex = max(0, min(currentIndex, videos.count - 1))
        }
    }
    
    private func changeVideo(offset: Int) {
        advance(forward: offset > 0, auto: false)
    }

    private func advance(forward: Bool, auto: Bool) {
        slideshowTask?.cancel()
        if auto && repeatMode == .one {
            playerManager.restart()
            return
        }
        guard let newIndex = targetIndex(forward: forward, auto: auto) else {
            playerManager.player.pause()
            return
        }
        goTo(index: newIndex)
    }

    private func targetIndex(forward: Bool, auto: Bool) -> Int? {
        guard videos.count > 1 else {
            return (auto && repeatMode == .all) ? currentIndex : nil
        }
        if isShuffle {
            return videos.indices.filter { $0 != currentIndex }.randomElement()
        }
        if forward {
            let n = currentIndex + 1
            if n < videos.count { return n }
            return repeatMode == .all ? 0 : nil
        } else {
            let p = currentIndex - 1
            if p >= 0 { return p }
            return repeatMode == .all ? videos.count - 1 : nil
        }
    }

    private func goTo(index newIndex: Int) {
        guard newIndex >= 0 && newIndex < videos.count else { return }

        saveCurrentProgress()

        let generator = UIImpactFeedbackGenerator(style: .medium)
        generator.impactOccurred()

        // 自動送り時に変換待ちが発生しないよう、動画切り替えで画質をオリジナルへ戻す
        prepareTask?.cancel()
        isPreparingQuality = false
        selectedQuality = "original"
        let newVideo = videos[newIndex]
        guard let newURL = ServerAuth.mediaURL(
            address: serverAddress,
            path: "/video/\(newVideo.id)",
            query: [URLQueryItem(name: "q", value: selectedQuality)]
        ) else { return }
        isChangingVideo = true

        currentIndex = newIndex
        playingVideoID = newVideo.id
        PlaybackHistoryManager.shared.saveLastPlayed(id: newVideo.id)

        let startAt = isSlideshow
            ? randomStart(for: newVideo)
            : PlaybackSyncService.shared.resumeTime(videoID: newVideo.id) ?? 0
        playerManager.changeVideo(to: newURL, startAt: startAt)

    }

    private func randomStart(for video: RemoteVideoInfo) -> Double {
        let maxStart = video.duration - slideshowClipDuration
        guard maxStart > 1 else { return 0 }
        return Double.random(in: 0...maxStart)
    }

    private func scheduleSlideshowAdvance() {
        slideshowTask?.cancel()
        let dur = slideshowClipDuration
        slideshowTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(dur * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard isSlideshow else { return }
                advance(forward: true, auto: true)
            }
        }
    }

    private func handlePlaybackEnded() {
        if videos.indices.contains(currentIndex) {
            PlaybackSyncService.shared.clearProgress(videoID: videos[currentIndex].id)
        }
        if repeatMode == .one {
            playerManager.restart()
            return
        }
        if isSlideshow || isContinuous || isShuffle {
            advance(forward: true, auto: true)
        }
    }

    private func cycleRepeatMode() {
        switch repeatMode {
        case .off: repeatMode = .all
        case .all: repeatMode = .one
        case .one: repeatMode = .off
        }
    }

    private func toggleSlideshow() {
        isSlideshow.toggle()
        if isSlideshow {
            playerManager.seek(toSeconds: randomStart(for: videos[currentIndex]))
            playerManager.player.play()
            scheduleSlideshowAdvance()
        } else {
            slideshowTask?.cancel()
        }
    }

    private func toggleFavorite() {
        favorites.toggle(videos[currentIndex].id)
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.impactOccurred()
    }

    /// 手元で観ている位置から，Mac で続きを再生する（HR0101/ArkServer#153）。
    private func tossToMac() {
        guard videos.indices.contains(currentIndex) else { return }
        let video = videos[currentIndex]
        let position = playerManager.currentTime
        Task {
            await macPlayback.play(
                videoID: video.id,
                albumID: nil,
                startSeconds: position.isFinite && position > 0 ? position : nil,
                serverAddress: serverAddress,
                remote: remoteControlViewModel,
                onOpened: handOffToMac
            )
        }
    }

    /// Mac で開けたら，手元は止めて小さくし，リモコンを出す（二重に鳴らさない）。
    private func handOffToMac() {
        playerManager.player.pause()
        saveCurrentProgress()
        Haptics.medium()
        // ショートから開いた画面は全画面の上にあり，リモコンのシートを重ねられないので止めるだけにする
        guard !isPresentedFromShorts else { return }
        isMinimized = true
        navState.isShowingRemote = true
    }

    private func saveCurrentProgress() {
        guard videos.indices.contains(currentIndex), !isSlideshow, !isChangingVideo else { return }
        if playerManager.duration > 0 && playerManager.currentTime >= playerManager.duration - 2 {
            PlaybackSyncService.shared.clearProgress(videoID: videos[currentIndex].id)
            return
        }
        PlaybackSyncService.shared.recordProgress(
            videoID: videos[currentIndex].id,
            time: playerManager.currentTime,
            force: true
        )
    }
}
