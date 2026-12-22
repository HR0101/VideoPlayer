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


// MARK: - メインビュー
struct RemoteVideoListView: View {
    private struct ShortsLaunchRequest: Identifiable {
        let id = UUID()
        let video: RemoteVideoInfo
        let playlist: [RemoteVideoInfo]
        let startTime: Double?
    }

    private let shortsMaxDuration: Double = 60

    let serverName: String
    let serverAddress: String
    let albumID: String
    var allServerAlbums: [RemoteAlbumInfo] = []
    var initialVideoToPlay: RemoteVideoInfo? = nil
    var initialStartTime: Double? = nil
    var isPresentedFromShorts: Bool = false
    
    @EnvironmentObject private var connection: ServerConnectionViewModel
    @EnvironmentObject var navState: AppNavigationState
    @EnvironmentObject var appSettings: AppSettings
    @EnvironmentObject var remoteControlViewModel: RemoteControlViewModel
    
    @StateObject private var viewModel = RemoteVideoListViewModel()
    @State private var showEmptyMessage = false
    @State private var videoToPlay: RemoteVideoInfo?
    @State private var playingVideoID: String?
    @State private var isPlayerMinimized: Bool = false
    @State private var photoToView: RemoteVideoInfo?
    @State private var videoForInfoSheet: RemoteVideoInfo?
    /// メニュー「タグと星」で開くシートの対象（HR0101/ArkServer#121）。
    @State private var videoForTagEditor: RemoteVideoInfo?
    
    @State private var gridColumnCount: Int = 3
    @State private var lastPlayedID: String?
    
    @AppStorage("isListViewMode") private var isListViewMode = false

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private func adaptiveGridColumns(for width: CGFloat) -> [GridItem] {
        let count: Int
        if horizontalSizeClass == .regular {
            if width > 1100 { count = 7 }
            else if width > 900 { count = 6 }
            else if width > 600 { count = 5 }
            else { count = 4 }
        } else {
            count = 3
        }
        return Array(repeating: GridItem(.flexible(), spacing: 8), count: count)
    }

    @State private var isSelectionMode = false
    @State private var selectedVideoIDs = Set<String>()
    @State private var showMoveTargetSheet = false

    @State private var shortsLaunchRequest: ShortsLaunchRequest? = nil
    @State private var showShortsFavoritesPlayer = false
    @State private var selectedShortsFavoriteIndex: Int = 0
    @State private var isShortsPlaying: Bool = true
    
    @State private var showUploadSourceMenu = false
    @State private var showVariantFinder = false
    @State private var showSwipeSort = false
    /// 「Macで再生」の送信と失敗の表示（#10）。
    @StateObject private var macPlayback = MacPlaybackController()
    @State private var showPhotoPicker = false
    @State private var showDocumentPicker = false
    @State private var itemsPendingDeletion: [PickedMediaItem] = []
    @State private var showDeletePrompt = false
    @State private var showDeleteConfirmation = false
    @State private var targetVideoIDsToDelete: [String] = []
    
    @State private var showAlbumNav = false
    @State private var selectedAlbumIDForNav: String?
    
    @EnvironmentObject var downloadManager: TransferCenter
    @ObservedObject private var favorites = FavoritesManager.shared

    // コントロール表示用の状態はDraggablePlayerViewに移動しました

    private let primaryDarkColor = Color.appDarkBackground
    private let accentGlowColor  = Color.appGold

    private var columns: [GridItem] { Array(repeating: GridItem(.flexible(), spacing: 8), count: gridColumnCount) }
    private var currentSortOrder: RemoteSortOrder {
        isPhotoSortContext ? appSettings.remotePhotoAlbumSortOrder : appSettings.remoteVideoAlbumSortOrder
    }

    private var emptyMessage: String {
        switch albumID {
        case "HISTORY": return "再生履歴はありません。"
        case "FAVORITES": return "お気に入りに追加したメディアが\nここに表示されます。"
        case _ where isSmartAlbum: return "条件に合うメディアはありません。"
        default: return "右上のアップロードボタンから\n動画や写真を追加してください。"
        }
    }

    private var videos: [RemoteVideoInfo] { viewModel.videos }
    private var sortedAndFilteredVideos: [RemoteVideoInfo] {
        viewModel.sortedAndFilteredVideos(for: albumID, sortOrder: currentSortOrder)
    }

    var body: some View {
        ZStack {
            if !isPresentedFromShorts {
                AppBackground()
                
                Group {
                    if viewModel.isLoading {
                        VStack(spacing: 20) {
                            ProgressView().scaleEffect(1.5).tint(accentGlowColor)
                            Text("読み込み中...").foregroundColor(.secondary).font(.headline)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if albumID != "HOME" && showEmptyMessage && videos.isEmpty && (viewModel.errorMessage == nil || isVirtualAlbum) {
                        VStack(spacing: 16) {
                            Image(systemName: "film.circle").font(.system(size: 64)).foregroundColor(.secondary)
                            Text(isVirtualAlbum ? "メディアがありません" : "動画がありません").font(.title3.weight(.medium)).foregroundColor(.secondary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        GeometryReader { geo in
                            if albumID == "SHORTS" {
                                RemoteShortsPlayerView(videos: sortedAndFilteredVideos, serverAddress: serverAddress, allServerAlbums: allServerAlbums, initialVideoToPlay: initialVideoToPlay) { playing in
                                    isShortsPlaying = playing
                                }
                                .id((initialVideoToPlay?.id ?? "shorts") + navState.shortsJumpTrigger.uuidString)
                            } else if albumID == "SHORTS_FAVORITES" {
                                shortsFavoritesGrid(width: geo.size.width)
                            } else if albumID == "HOME" {
                                homeFeedList
                            } else {
                                if isListViewMode { videoList } else { videoGrid(width: geo.size.width) }
                            }
                        }
                    }
                }
                
                if let error = viewModel.errorMessage {
                  VStack {
                    Spacer()
                    ArkErrorBanner(message: error, actionTitle: "再試行") {
                      Task { await fetchVideosFromServer(forceRefresh: true) }
                    }.padding()
                  }
                }

                if albumID == "SHORTS", videos.isEmpty {
                  VStack {
                    HStack {
                      Spacer()
                      Button("閉じる") { navState.isShowingShorts = false }.minimumTapTarget()
                    }
                    Spacer()
                  }.padding()
                }
                
                if isSelectionMode {
                    selectionActionOverlay
                }
            } // close if !isPresentedFromShorts
            
            if let video = videoToPlay {
                let onlyVideos = sortedAndFilteredVideos.filter { !$0.isPhoto }
                let playerStartTime = video.id == initialVideoToPlay?.id ? initialStartTime : nil
                if let initialIndex = onlyVideos.firstIndex(where: { $0.id == video.id }) {
                    DraggablePlayerView(
                        videos: onlyVideos,
                        initialIndex: initialIndex,
                        serverAddress: serverAddress,
                        videoToPlay: $videoToPlay,
                        playingVideoID: $playingVideoID,
                        isMinimized: $isPlayerMinimized,
                        initialStartTime: playerStartTime,
                        isPresentedFromShorts: isPresentedFromShorts
                    )
                    .id(video.id)
                    .onAppear { if let id = playingVideoID { lastPlayedID = id } }
                    .onDisappear { lastPlayedID = PlaybackHistoryManager.shared.getLastPlayedID() }
                    .zIndex(100)
                } else {
                    DraggablePlayerView(
                        videos: [video],
                        initialIndex: 0,
                        serverAddress: serverAddress,
                        videoToPlay: $videoToPlay,
                        playingVideoID: $playingVideoID,
                        isMinimized: $isPlayerMinimized,
                        initialStartTime: playerStartTime,
                        isPresentedFromShorts: isPresentedFromShorts
                    )
                    .id(video.id)
                    .onAppear { if let id = playingVideoID { lastPlayedID = id } }
                    .onDisappear { lastPlayedID = PlaybackHistoryManager.shared.getLastPlayedID() }
                    .zIndex(100)
                }
            }
        }
        .arkAnimation(ArkMotion.standard, value: isSelectionMode)
        .navigationTitle(allServerAlbums.first { $0.id == albumID }?.libraryTitle ?? serverName)
        .navigationBarTitleDisplayMode(albumID == "HOME" ? .large : .inline)
        // 選択中は左上に「すべて選択」を置くので、戻るボタンは隠す（並ぶと窮屈）。
        .navigationBarBackButtonHidden(isSelectionMode)
        .searchable(text: $viewModel.searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "ライブラリを検索")
        .toolbar(shouldHideNavigationBar ? .hidden : .visible, for: .navigationBar)
        .toolbar((videoToPlay != nil && !isPlayerMinimized) || (albumID == "SHORTS" && isShortsPlaying) ? .hidden : .automatic, for: .tabBar)
        .fullScreenCover(isPresented: $showShortsFavoritesPlayer) {
            RemoteShortsFavoritesPlayerView(
                videos: sortedAndFilteredVideos,
                serverAddress: serverAddress,
                allServerAlbums: allServerAlbums,
                initialIndex: selectedShortsFavoriteIndex
            )
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
              if isSelectionMode { Text("\(selectedVideoIDs.count)件選択").font(.headline) }
            }
            ToolbarItem(placement: .navigationBarLeading) {
                if isSelectionMode {
                    Button(selectedVideoIDs.count == videos.count ? "選択解除" : "すべて選択") {
                        if selectedVideoIDs.count == videos.count { selectedVideoIDs.removeAll() } else { selectedVideoIDs = Set(videos.map { $0.id }) }
                    }
                }
            }
            
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if isSelectionMode {
                    Button("完了") { isSelectionMode = false; selectedVideoIDs.removeAll() }
                        .font(.body.weight(.semibold))
                } else {
                    if albumID == "HOME" {
                      Button(action: showShorts) { Label("ショート", systemImage: "flame.fill") }
                    } else {
                        Menu {
                            // スマートアルバムの中身は規則で決まるので，選んで削除・移動はさせない。
                            if !isSmartAlbum {
                                Button("選択") { withArkAnimation { isSelectionMode = true } }
                                  .disabled(videos.isEmpty)
                            }
                            Button {
                                withArkAnimation(ArkMotion.snappy) { isListViewMode.toggle() }
                            } label: {
                                Label(isListViewMode ? "グリッド表示" : "リスト表示",
                                      systemImage: isListViewMode ? "square.grid.2x2" : "list.bullet")
                            }

                            if !isVirtualAlbum {
                                Button { showUploadSourceMenu = true } label: {
                                    Label("メディアを追加", systemImage: "icloud.and.arrow.up")
                                }
                            }

                            if albumID != "SHORTS" {
                                Button {
                                    if let video = sortedAndFilteredVideos.filter({ isShortVideo($0) }).randomElement() {
                                        openShortsPlayer(video: video, startTime: nil)
                                    }
                                } label: {
                                    Label("ランダムでショートを再生", systemImage: "flame")
                                }
                                .disabled(sortedAndFilteredVideos.filter { isShortVideo($0) }.isEmpty)
                            }

                            if !isVirtualAlbum {
                                Button { showSwipeSort = true } label: {
                                    Label("スワイプで仕分け", systemImage: "hand.draw")
                                }
                                .disabled(sortedAndFilteredVideos.isEmpty)
                                if sortedAndFilteredVideos.filter({ !$0.isPhoto }).count >= 2 {
                                    Button {
                                        showVariantFinder = true
                                    } label: {
                                        Label("差分動画を探す", systemImage: "rectangle.on.rectangle.angled")
                                    }
                                }
                                // 並び順は項目が多いので、サブメニューにまとめてメニュー全体を短く保つ。
                                Menu {
                                    Picker("並び替え", selection: sortOrderBinding) {
                                        ForEach(RemoteSortOrder.allCases) { order in
                                            Text(order.rawValue).tag(order)
                                        }
                                    }
                                } label: {
                                    Label("並び替え", systemImage: "arrow.up.arrow.down")
                                }
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .accessibilityLabel("その他の操作")
                    }
                }
            }
        }
        .confirmationDialog("メディアを追加", isPresented: $showUploadSourceMenu, titleVisibility: .visible) {
            Button("写真アプリから選ぶ") { showPhotoPicker = true }
            Button("ファイルアプリから選ぶ") { showDocumentPicker = true }
            Button("キャンセル", role: .cancel) {}
        }
        .fullScreenCover(isPresented: $showVariantFinder, onDismiss: refreshAfterSorting) {
            RemoteVariantFinderView(
                serverAddress: serverAddress,
                albumID: albumID,
                videos: sortedAndFilteredVideos.filter { !$0.isPhoto }
            )
        }
        .fullScreenCover(isPresented: $showSwipeSort) { swipeSortView }
        .reloadAfterUploads(to: albumID, center: downloadManager) {
            Task { await fetchVideosFromServer(forceRefresh: true) }
        }
        .macPlaybackFeedback(macPlayback) { failure in
            Task {
                await macPlayback.retry(failure, remote: remoteControlViewModel, onOpened: openRemote)
            }
        }
        .sheet(isPresented: $viewModel.needsStepUp) { PINAuthSheet(stepUp: true) }
        .onChange(of: viewModel.sessionExpired) { _, expired in
          guard expired, connection.currentAddress == serverAddress else { return }
          navState.isShowingShorts = false
          navState.selectedTab = .home
          Task { await connection.fetchAlbums(serverAddress: serverAddress) }
        }
        .sheet(isPresented: $showMoveTargetSheet) { moveTargetSheet }
        .sheet(isPresented: $showPhotoPicker) { ServerPhotoPicker { items in handlePickedMedia(items: items) } }
        .sheet(isPresented: $showDocumentPicker) { ServerDocumentPicker { items in handlePickedMedia(items: items) } }
        .alert("アップロード完了", isPresented: $showDeletePrompt) {
            Button("元のファイルを削除", role: .destructive) { deletePendingItems() }
            Button("残す", role: .cancel) { cleanUpTempFiles() }
        } message: {
            Text("アップロードしたメディアを元のアプリから削除しますか？\n（写真アプリの場合はOSの削除確認が表示されます）")
        }
        .confirmationDialog("削除オプション", isPresented: $showDeleteConfirmation, titleVisibility: .visible) {
            if serverName == "ALL VIDEOS" || serverName == "ALL PHOTOS" {
                Button("ゴミ箱に入れる", role: .destructive) {
                    performDelete(completely: false)
                }
            } else {
                Button("アルバムから外す", role: .destructive) {
                    performDelete(completely: false)
                }
            }
            Button("完全に削除", role: .destructive) {
                performDelete(completely: true)
            }
            Button("キャンセル", role: .cancel) {
                targetVideoIDsToDelete.removeAll()
            }
        } message: {
            Text(serverName == "ALL VIDEOS" || serverName == "ALL PHOTOS" ? "「ゴミ箱に入れる」はサーバーのゴミ箱へ移動し、後から元に戻せます。「完全に削除」はサーバーやパソコンからも完全に削除され元に戻せません。" : "「アルバムから外す」はアルバムから消すだけですが、「完全に削除」はサーバーやパソコンからも動画を完全に削除します。")
        }
        .fullScreenCover(item: $photoToView) { photo in
            let onlyPhotos = sortedAndFilteredVideos.filter { $0.isPhoto }
            if let initialIndex = onlyPhotos.firstIndex(where: { $0.id == photo.id }) {
                RemotePhotoViewer(
                    photos: onlyPhotos,
                    initialIndex: initialIndex,
                    serverAddress: serverAddress,
                    isPresented: Binding(get: { photoToView != nil }, set: { if !$0 { photoToView = nil } }),
                    downloadManager: downloadManager
                )
            } else {
                RemotePhotoViewer(
                    photos: [photo],
                    initialIndex: 0,
                    serverAddress: serverAddress,
                    isPresented: Binding(get: { photoToView != nil }, set: { if !$0 { photoToView = nil } }),
                    downloadManager: downloadManager
                )
            }
        }
        .fullScreenCover(item: $shortsLaunchRequest) { request in
            // item ベースで提示することで、タップした動画が確実に initialVideoToPlay に渡る
            // （isPresented + 別 @State だと未反映の nil で生成され、ランダム再生になっていた）
            RemoteShortsPlayerView(videos: request.playlist, serverAddress: serverAddress, allServerAlbums: allServerAlbums, initialVideoToPlay: request.video, initialStartTime: request.startTime)
                .id(request.id)
        }
        .sheet(item: $videoForInfoSheet) { video in VideoInfoSheetView(video: video, serverAddress: serverAddress, downloadManager: downloadManager) }
        .sheet(item: $videoForTagEditor) { video in MediaTagEditorSheet(video: video) }
        // スマートアルバムは，タグ・星・規則が変わったら絞り込み直す（全件はキャッシュから取るので軽い）。
        // 画面全体を描き直さないよう，ここでは監視せず，変わる直前の知らせだけを受ける。
        .onReceive(MediaMetadataManager.shared.objectWillChange) { _ in refetchIfSmartAlbum() }
        .task { 
            if let initial = initialVideoToPlay, albumID != "SHORTS" {
                if initial.isPhoto { photoToView = initial }
                else {
                  videoToPlay = initial
                  playingVideoID = initial.id
                }
            }
            if videos.isEmpty { await fetchVideosFromServer() }
            lastPlayedID = PlaybackHistoryManager.shared.getLastPlayedID()
        }
        .onChange(of: allServerAlbums) { _, newAlbums in
            if isVirtualAlbum && videos.isEmpty && !newAlbums.isEmpty {
                Task { await fetchVideosFromServer(forceRefresh: true) }
            }
        }
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                showEmptyMessage = true
            }
        }
        .onShake {
            playRandomVideo()
        }
        .navigationDestination(isPresented: $showAlbumNav) {
            if let pid = selectedAlbumIDForNav, let album = allServerAlbums.first(where: { $0.id == pid }) {
                RemoteVideoListView(serverName: album.name, serverAddress: serverAddress, albumID: pid, allServerAlbums: allServerAlbums)
            }
        }
    }
    
    private var selectedVideoCount: Int {
        sortedAndFilteredVideos.filter { selectedVideoIDs.contains($0.id) && !$0.isPhoto }.count
    }

    private var selectedVideosOnly: [RemoteVideoInfo] {
        sortedAndFilteredVideos.filter { selectedVideoIDs.contains($0.id) && !$0.isPhoto }
    }

    private var selectionActionOverlay: some View {
        VStack {
            Spacer()
            VStack(spacing: 0) {
                HStack(spacing: 14) {
                    Button(action: { Haptics.warning(); deleteSelectedVideos() }) {
                        Label("\(selectedVideoIDs.count)件削除", systemImage: "trash")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(selectionButtonBackground(enabled: !selectedVideoIDs.isEmpty, color: .appHeart))
                            .foregroundStyle(selectedVideoIDs.isEmpty ? Color.appTextTertiary : Color.appOnDestructive)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(PressableCardStyle(scale: 0.97))
                    .disabled(selectedVideoIDs.isEmpty)

                    if !isVirtualAlbum {
                        Button(action: { Haptics.light(); showMoveTargetSheet = true }) {
                            Label("移動", systemImage: "folder")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                                .background(selectionButtonBackground(enabled: !selectedVideoIDs.isEmpty, color: .appGold))
                                .foregroundStyle(selectedVideoIDs.isEmpty ? Color.appTextTertiary : Color.appOnBlueAccent)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(PressableCardStyle(scale: 0.97))
                        .disabled(selectedVideoIDs.isEmpty)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
            }
            .background(Color.appDarkSurface)
            .overlay(Rectangle().frame(height: 0.5).foregroundStyle(Color.appSeparator), alignment: .top)
        }
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    /// 選択バーのボタンの地。選べるときは単色の塗り、選べないときは控えめな灰色。
    private func selectionButtonBackground(enabled: Bool, color: Color) -> AnyShapeStyle {
        AnyShapeStyle(enabled ? color : Color.appControl)
    }

    // MARK: - ランダム再生機能
    private func playRandomVideo() {
        guard !isSelectionMode, !videos.isEmpty else { return }
        let onlyVideos = videos.filter { !$0.isPhoto }
        guard let randomVideo = onlyVideos.randomElement() else { return }
        
        let generator = UIImpactFeedbackGenerator(style: .medium)
        generator.impactOccurred()
        
        playingVideoID = randomVideo.id
        PlaybackHistoryManager.shared.saveLastPlayed(id: randomVideo.id)
        videoToPlay = randomVideo
    }
    
    // MARK: - アイコン（グリッド）表示
    private func videoGrid(width: CGFloat) -> some View {
        ScrollView {
            LazyVGrid(columns: adaptiveGridColumns(for: width), spacing: 8) {
                ForEach(sortedAndFilteredVideos) { video in
                    thumbnailCell(for: video)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 16)
            .padding(.bottom, isSelectionMode ? 100 : 0)
        }
        .refreshable { await fetchVideosFromServer(forceRefresh: true) }
    }

    // MARK: - リスト表示
    private var videoList: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                ForEach(sortedAndFilteredVideos) { video in
                    listRow(for: video)
                }
            }
            .padding(.vertical, 16)
            .padding(.bottom, isSelectionMode ? 100 : 0)
        }
        .refreshable { await fetchVideosFromServer(forceRefresh: true) }
    }
    
    private var homeFeedList: some View {
      let recent = sortedAndFilteredVideos
      let shorts = recent.lazy.filter { isShortVideo($0) }.prefix(16)
      return ScrollView {
        LazyVStack(alignment: .leading, spacing: 20) {
          HStack(alignment: .top, spacing: 12) {
            shortcut("ショート", "縦スワイプで連続再生", "flame.fill", .orange) { showShorts() }
            shortcut("オフライン", "保存済みの動画", "arrow.down.circle.fill", .accentColor) { navState.selectedTab = .offline }
          }
          if !shorts.isEmpty {
            Text("ショートで視聴").font(.title2.bold())
            ScrollView(.horizontal) {
              LazyHStack(spacing: 12) {
                ForEach(Array(shorts)) { video in
                  Button { openShortsPlayer(video: video) } label: {
                    homeThumbnail(video, ratio: 2.0 / 3).frame(width: 144)
                  }
                  .buttonStyle(PressableCardStyle())
                  .accessibilityLabel(video.filename.cleanVideoTitle)
                }
              }
            }.scrollIndicators(.hidden)
          }
          Text("最近の動画").font(.title2.bold())
          if recent.isEmpty {
            ArkEmptyStateView(icon: "film", title: "動画が見つかりません", actionTitle: "ファイルを開く") {
              navState.selectedTab = .album
            }
          }
          LazyVGrid(columns: [GridItem(.adaptive(minimum: 158), spacing: 12)], alignment: .leading, spacing: 20) {
            ForEach(recent) { video in
              Button { handleVideoTap(video) } label: {
                VStack(alignment: .leading, spacing: 7) {
                  homeThumbnail(video, ratio: 16.0 / 9)
                  Text(video.filename.cleanVideoTitle).font(.subheadline.weight(.medium))
                    .lineLimit(2, reservesSpace: true).multilineTextAlignment(.leading)
                  Text(video.importDate, style: .date).font(.caption).foregroundStyle(.secondary)
                }
              }
              .buttonStyle(PressableCardStyle())
              .contextMenu { videoContextMenu(video) }
            }
          }
        }.padding()
      }
      .refreshable { await fetchVideosFromServer(forceRefresh: true) }
    }

    private func showShorts() {
      navState.targetShortsVideo = nil
      navState.isShowingShorts = true
    }

    private func homeThumbnail(_ video: RemoteVideoInfo, ratio: CGFloat) -> some View {
      Color.clear.aspectRatio(ratio, contentMode: .fit).overlay {
        RemoteVideoThumbnailView(
          thumbnailURL: ServerAuth.mediaURL(address: serverAddress, path: "/thumbnail/\(video.id)"),
          duration: video.duration, forceSquare: false
        )
      }.clipShape(RoundedRectangle(cornerRadius: ArkTheme.radiusM))
    }

    private func shortcut(_ title: String, _ subtitle: String, _ symbol: String, _ tint: Color, action: @escaping () -> Void) -> some View {
      Button(action: action) {
        VStack(alignment: .leading, spacing: 6) {
          Image(systemName: symbol).foregroundStyle(tint).font(.title2)
          Text(title).font(.headline)
          Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2, reservesSpace: true)
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading).padding(14).glassCard()
      }.buttonStyle(PressableCardStyle())
    }

    // MARK: - グリッド用のセル
    @ViewBuilder
    private func thumbnailCell(for video: RemoteVideoInfo) -> some View {
        let isLastPlayed = video.id == lastPlayedID
        ZStack(alignment: .topTrailing) {
            RemoteVideoThumbnailView(thumbnailURL: ServerAuth.mediaURL(address: serverAddress, path: "/thumbnail/\(video.id)"), duration: video.duration)
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(isLastPlayed ? accentGlowColor : Color.white.opacity(0.15), lineWidth: isLastPlayed ? 2.5 : 0.5))
                .opacity(isSelectionMode && selectedVideoIDs.contains(video.id) ? 0.6 : 1.0)
            
            if isSelectionMode {
                let isSelected = selectedVideoIDs.contains(video.id)
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3.weight(.bold)).foregroundColor(isSelected ? accentGlowColor : .white)
                    .padding(8)
                    .background(Group { if !isSelected { Color.black.opacity(0.4).clipShape(Circle()) } })
            }
        }
        .overlay(alignment: .topLeading) {
            if favorites.isFavorite(video.id) {
                Image(systemName: "heart.fill")
                    .font(.caption).foregroundColor(.appHeart)
                    .padding(6).background(Color.black.opacity(0.5)).clipShape(Circle()).padding(8)
            }
        }
        .overlay(alignment: .bottomLeading) {
            MediaRatingBadge(videoID: video.id)
                .padding(6)
        }
        .contentShape(Rectangle())
        .onTapGesture { handleVideoTap(video) }
        .contextMenu { videoContextMenu(video) }
    }
    
    // MARK: - リスト用の行
    @ViewBuilder
    private func listRow(for video: RemoteVideoInfo) -> some View {
        let isLastPlayed = video.id == lastPlayedID
        HStack(spacing: 16) {
            ZStack(alignment: .topTrailing) {
                RemoteVideoThumbnailView(thumbnailURL: ServerAuth.mediaURL(address: serverAddress, path: "/thumbnail/\(video.id)"), duration: video.duration)
                    .frame(width: 80, height: 80)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(isLastPlayed ? accentGlowColor : Color.white.opacity(0.15), lineWidth: isLastPlayed ? 2 : 0.5))
                
                if isSelectionMode {
                    let isSelected = selectedVideoIDs.contains(video.id)
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.body.weight(.bold)).foregroundColor(isSelected ? accentGlowColor : .white)
                        .padding(4).background(Group { if !isSelected { Color.black.opacity(0.4).clipShape(Circle()) } })
                }
            }
            
            VStack(alignment: .leading, spacing: 6) {
                Text(video.filename.cleanVideoTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.primary)
                    .lineLimit(2)
                
                Text(video.importDate, style: .date)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    
                Label(video.isPhoto ? "写真" : "動画", systemImage: video.isPhoto ? "photo" : "film")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Color.appTextSecondary)

                MediaMetadataLine(videoID: video.id)
            }
            Spacer()

            if favorites.isFavorite(video.id) {
                Image(systemName: "heart.fill")
                    .font(.subheadline)
                    .foregroundColor(.appHeart)
            }

            Image(systemName: "chevron.right")
                .font(.subheadline)
                .foregroundStyle(Color.appTextTertiary)
        }
        .padding(12)
        .glassCard(cornerRadius: AppTheme.radiusM)
        .padding(.horizontal, 16)
        .contentShape(Rectangle())
        .opacity(isSelectionMode && selectedVideoIDs.contains(video.id) ? 0.7 : 1.0)
        .onTapGesture { handleVideoTap(video) }
        .contextMenu { videoContextMenu(video) }
    }
    
    // MARK: - 共通のアクション（タップ・メニュー）
    private func handleVideoTap(_ video: RemoteVideoInfo) {
        if isSelectionMode {
            Haptics.soft()
            if selectedVideoIDs.contains(video.id) { selectedVideoIDs.remove(video.id) } else { selectedVideoIDs.insert(video.id) }
        } else {
            Haptics.light()
            if video.isPhoto { 
                photoToView = video
            } else {
                playingVideoID = video.id
                PlaybackHistoryManager.shared.saveLastPlayed(id: video.id)
                videoToPlay = video
                withArkAnimation(ArkMotion.snappy) {
                    isPlayerMinimized = false
                }
            }
        }
    }

    private func openShortsPlayer(video: RemoteVideoInfo, startTime: Double? = nil, playbackKey: String? = nil) {
        let cardStartTime = playbackKey.flatMap { FeedPlaybackManager.shared.times[$0] }
        let sharedStartTime = playbackKey == nil ? FeedPlaybackManager.shared.times[video.id] : nil
        let resolvedStartTime = startTime ?? cardStartTime ?? sharedStartTime ?? 0
        #if DEBUG
        print("ShortsLaunch tappedID=\(video.id) title=\(video.filename) start=\(resolvedStartTime)")
        #endif
        shortsLaunchRequest = ShortsLaunchRequest(
            video: video,
            playlist: shortsLaunchPlaylist(startingWith: video),
            startTime: resolvedStartTime
        )
    }

    private func shortsLaunchPlaylist(startingWith video: RemoteVideoInfo) -> [RemoteVideoInfo] {
        let baseVideos = uniqueVideosByID(sortedAndFilteredVideos).filter { isShortVideo($0) && $0.id != video.id }
        return [video] + baseVideos
    }

    private func uniqueVideosByID(_ source: [RemoteVideoInfo]) -> [RemoteVideoInfo] {
        var seenIDs = Set<String>()
        return source.filter { video in
            seenIDs.insert(video.id).inserted
        }
    }

    /// 保存。動画は，写真アプリか，このアプリの中かを選ぶ（写真はいつも写真アプリ）。
    @ViewBuilder
    private func saveMenu(_ video: RemoteVideoInfo) -> some View {
        if video.isPhoto || video.duration == 0 {
            Button { save(video, to: .photos) } label: { Label("写真アプリに保存", systemImage: "square.and.arrow.down") }
        } else {
            Menu {
                Button { save(video, to: .photos) } label: { Label("写真アプリに保存", systemImage: "photo.on.rectangle") }
                Button { save(video, to: .app) } label: { Label("このアプリに保存", systemImage: "iphone.and.arrow.forward") }
            } label: {
                Label("保存", systemImage: "square.and.arrow.down")
            }
        }
    }

    private func save(_ video: RemoteVideoInfo, to destination: TransferJob.Destination) {
        guard let url = ServerAuth.mediaURL(address: serverAddress, path: "/video/\(video.id)") else { return }
        downloadManager.startDownload(
            url: url, serverAddress: serverAddress, filename: video.filename,
            isPhoto: video.isPhoto || video.duration == 0, destination: destination
        )
    }

    private func isShortVideo(_ video: RemoteVideoInfo) -> Bool {
        !video.isPhoto && video.duration > 0 && video.duration <= shortsMaxDuration
    }
    
    @ViewBuilder
    private func videoContextMenu(_ video: RemoteVideoInfo) -> some View {
        if !video.isPhoto {
            Button {
                playOnMac(video)
            } label: {
                Label("Macで再生", systemImage: "display.and.arrow.down")
            }
            .disabled(macPlayback.isOpening)
        }
        Button { videoForInfoSheet = video } label: { Label("詳細情報", systemImage: "info.circle") }
        Button { videoForTagEditor = video } label: { Label("タグと星", systemImage: "tag") }
        Button {
            favorites.toggle(video.id)
            if albumID == "FAVORITES" { Task { await fetchVideosFromServer() } }
        } label: {
            let fav = favorites.isFavorite(video.id)
            Label(fav ? "お気に入りから削除" : "お気に入りに追加", systemImage: fav ? "heart.slash" : "heart")
        }
        saveMenu(video)

        if albumID == "FAVORITES" {
            Button(role: .destructive) {
                favorites.remove(video.id)
                Task { await fetchVideosFromServer() }
            } label: { Label("お気に入りから削除", systemImage: "heart.slash") }
        } else if serverName != "ALL VIDEOS" && serverName != "ALL PHOTOS" && !isSmartAlbum {
            if albumID == "HISTORY" {
                Button(role: .destructive) {
                    PlaybackHistoryManager.shared.removeHistory(id: video.id)
                    Task { await fetchVideosFromServer() }
                } label: { Label("履歴から削除", systemImage: "minus.circle") }
            } else {
                Button(role: .destructive) { deleteSingleVideo(id: video.id) } label: { Label("アルバムから外す", systemImage: "minus.circle") }
            }
        }
    }

    /// 成功したときだけリモコンへ移る。失敗したら，この画面に理由と「再試行」を出す（#10）。
    private func playOnMac(_ video: RemoteVideoInfo) {
        Task {
            await macPlayback.play(
                videoID: video.id,
                albumID: albumID,
                serverAddress: serverAddress,
                remote: remoteControlViewModel,
                onOpened: openRemote
            )
        }
    }

    private func openRemote() {
        Haptics.medium()
        navState.isShowingRemote = true
    }

    private var moveTargetSheet: some View {
        NavigationView {
            List(allServerAlbums.filter { $0.id != albumID }) { album in
                Button(action: { showMoveTargetSheet = false; executeMove(to: album.id) }) {
                    HStack { Image(systemName: album.type == "photo" ? "photo.on.rectangle.fill" : "folder.fill").foregroundColor(Color.appTextSecondary); Text(album.name).foregroundColor(.primary) }
                }
                .listRowBackground(Color.white.opacity(0.05))
            }
            .scrollContentBackground(.hidden)
            .background(Color.appDarkBackground.ignoresSafeArea())
            .navigationTitle("移動先を選択").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("キャンセル") { showMoveTargetSheet = false }.foregroundColor(Color.appIcon) } }
        }
    }
    
    // MARK: - API Calls
    private var isVirtualAlbum: Bool { albumID == "HISTORY" || albumID == "FAVORITES" || albumID == "SHORTS" || albumID == "HOME" || albumID == "SHORTS_FAVORITES" || isSmartAlbum }
    /// スマートアルバム（HR0101/ArkServer#121）。中身は規則で決まるので，「アルバムから外す」「削除」は出さない。
    private var isSmartAlbum: Bool { SmartAlbumRule.ruleID(fromVirtualAlbumID: albumID) != nil }

    private func refetchIfSmartAlbum() {
        guard isSmartAlbum else { return }
        Task { await viewModel.refilterSmartAlbum(albumID: albumID, serverAddress: serverAddress, allServerAlbums: allServerAlbums) }
    }
    private var shouldHideNavigationBar: Bool { (videoToPlay != nil && !isPlayerMinimized) || albumID == "SHORTS" || albumID == "SHORTS_FAVORITES" }
    private var isPhotoSortContext: Bool {
        if let album = allServerAlbums.first(where: { $0.id == albumID }) {
            return album.type == "photo" || album.name == "ALL PHOTOS"
        }
        return serverName == "ALL PHOTOS" || videos.contains(where: { $0.isPhoto }) && videos.allSatisfy { $0.isPhoto }
    }

    private var sortOrderBinding: Binding<RemoteSortOrder> {
        Binding(
            get: { currentSortOrder },
            set: { newValue in
                if isPhotoSortContext {
                    appSettings.remotePhotoAlbumSortOrder = newValue
                } else {
                    appSettings.remoteVideoAlbumSortOrder = newValue
                }
            }
        )
    }

    private func fetchVideosFromServer(forceRefresh: Bool = false) async {
        await viewModel.fetchVideos(serverAddress: serverAddress, albumID: albumID, allServerAlbums: allServerAlbums, forceRefresh: forceRefresh)
    }
    
    /// スワイプで仕分ける（#132）。今の並びのまま 1 枚ずつ出す。
    private var swipeSortView: some View {
        SwipeSortView(
            title: "スワイプで仕分け",
            serverAddress: serverAddress,
            sourceAlbumID: albumID,
            session: .album(sortedAndFilteredVideos),
            moveTargets: allServerAlbums.filter {
                $0.id != albumID && $0.name != "ALL VIDEOS" && $0.name != "ALL PHOTOS"
            },
            onApplied: refreshAfterSorting
        )
    }

    /// 仕分け・差分の削除のあとに，一覧を読み直す。
    private func refreshAfterSorting() {
        RemoteVideoListViewModel.invalidateAllMediaCache()
        Task { await fetchVideosFromServer(forceRefresh: true) }
    }

    private func executeMove(to targetID: String) {
        let ids = Array(selectedVideoIDs)
        Task {
            await viewModel.moveVideos(ids: ids, serverAddress: serverAddress, sourceAlbumID: albumID, targetAlbumID: targetID, allServerAlbums: allServerAlbums)
            isSelectionMode = false
            selectedVideoIDs.removeAll()
        }
    }
    
    private func deleteSelectedVideos() {
        let ids = Array(selectedVideoIDs)
        if albumID == "HISTORY" {
            for id in ids { PlaybackHistoryManager.shared.removeHistory(id: id) }
            isSelectionMode = false
            selectedVideoIDs.removeAll()
            Task { await fetchVideosFromServer() }
        } else if albumID == "FAVORITES" {
            for id in ids { favorites.remove(id) }
            isSelectionMode = false
            selectedVideoIDs.removeAll()
            Task { await fetchVideosFromServer() }
        } else {
            targetVideoIDsToDelete = ids
            showDeleteConfirmation = true
        }
    }
    
    private func deleteSingleVideo(id: String) {
        targetVideoIDsToDelete = [id]
        showDeleteConfirmation = true
    }
    
    private func performDelete(completely: Bool) {
        let ids = targetVideoIDsToDelete
        targetVideoIDsToDelete.removeAll()
        guard !ids.isEmpty else { return }
        
        Task {
            if completely {
                await viewModel.deleteVideosCompletely(ids: ids, serverAddress: serverAddress, albumID: albumID, allServerAlbums: allServerAlbums)
            } else {
                await viewModel.deleteVideos(ids: ids, serverAddress: serverAddress, albumID: albumID, allServerAlbums: allServerAlbums)
            }
            isSelectionMode = false
            selectedVideoIDs.removeAll()
        }
    }
    
    /// 選んだものを Mac へ送る。送るのは裏で続き（アプリを閉じても続く），進み具合は画面の下に出る。
    /// この回が全部終わったら，送れたものだけについて，元のファイルを消すか尋ねる。
    private func handlePickedMedia(items: [PickedMediaItem]) {
        Task {
            await downloadManager.enqueueUploads(
                items.map { (url: $0.tempURL, filename: $0.originalFilename) },
                serverAddress: serverAddress,
                albumID: albumID
            ) { finished in
                let sent = Set(finished.map(\.filename))
                itemsPendingDeletion = items.filter { sent.contains($0.originalFilename) }
                if !itemsPendingDeletion.isEmpty { showDeletePrompt = true }
            }
        }
    }
    
    private func deletePendingItems() {
        Task {
            for item in itemsPendingDeletion {
                do {
                    try await item.deleteAction()
                } catch {
                    print("元のファイルの削除に失敗しました: \(error)")
                }
            }
            cleanUpTempFiles()
        }
    }
    
    private func cleanUpTempFiles() {
        for item in itemsPendingDeletion {
            try? FileManager.default.removeItem(at: item.tempURL)
            try? FileManager.default.removeItem(at: item.tempURL.deletingLastPathComponent())
        }
        itemsPendingDeletion.removeAll()
    }
    
    @ViewBuilder
    private func shortsFavoritesGrid(width: CGFloat) -> some View {
        let clips = ShortsFavoritesManager.shared.clips
        if clips.isEmpty {
            VStack(spacing: 20) {
                Image(systemName: "heart.slash")
                    .font(.system(size: 64))
                    .foregroundColor(.secondary)
                Text("お気に入りショートはありません")
                    .font(.title3.weight(.medium))
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)
            ScrollView {
                LazyVGrid(columns: columns, spacing: 2) {
                    ForEach(Array(clips.enumerated()), id: \.offset) { index, clip in
                        let url = ServerAuth.mediaURL(address: serverAddress, path: "/thumbnail/\(clip.videoID)", query: [URLQueryItem(name: "time", value: String(Int(clip.startTime)))])
                        
                        Button {
                            selectedShortsFavoriteIndex = index
                            showShortsFavoritesPlayer = true
                        } label: {
                            GeometryReader { itemGeo in
                                AsyncImage(url: url) { phase in
                                    switch phase {
                                    case .empty: Rectangle().fill(Color.white.opacity(0.1))
                                    case .success(let image): image.resizable().aspectRatio(contentMode: .fill)
                                    case .failure: Rectangle().fill(Color.white.opacity(0.1)).overlay(Image(systemName: "film").foregroundColor(.secondary))
                                    @unknown default: EmptyView()
                                    }
                                }
                                .frame(width: itemGeo.size.width, height: itemGeo.size.height)
                                .clipped()
                            }
                            .aspectRatio(9/16, contentMode: .fit)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }
    
    /// 読み込み中のスケルトン表示（グリッド/リストの形を模倣）
    @ViewBuilder
    private var loadingSkeleton: some View {
        if isListViewMode {
            VStack(spacing: 12) {
                ForEach(0..<6, id: \.self) { _ in
                    HStack(spacing: 16) {
                        SkeletonCard(cornerRadius: AppTheme.radiusS)
                            .frame(width: 80, height: 80)
                        VStack(alignment: .leading, spacing: 8) {
                            SkeletonCard(cornerRadius: 4).frame(width: 160, height: 12)
                            SkeletonCard(cornerRadius: 4).frame(width: 90, height: 10)
                        }
                        Spacer()
                    }
                    .padding(12)
                    .glassCard(cornerRadius: AppTheme.radiusM)
                    .padding(.horizontal, 16)
                }
                Spacer()
            }
            .padding(.top, 16)
        } else {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(0..<12, id: \.self) { _ in
                        SkeletonCard(cornerRadius: AppTheme.radiusM)
                            .aspectRatio(1, contentMode: .fit)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 16)
            }
            .scrollDisabled(true)
        }
    }

    private func placeholderView(icon: String, title: String, message: String) -> some View {
        VStack(spacing: 20) {
            Image(systemName: icon)
                .font(.system(size: 64, weight: .light))
                .foregroundColor(Color.appTextSecondary)
            
            Text(title).font(.title2.weight(.bold)).foregroundColor(.primary).tracking(1.0)
            Text(message).font(.subheadline).foregroundColor(.secondary).multilineTextAlignment(.center).padding(.horizontal, 40).lineSpacing(6)
        }
        .padding()
    }
}
