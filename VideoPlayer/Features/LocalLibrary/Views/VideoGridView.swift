import SwiftUI
import AVFoundation

private struct VideoThumbnailPreferenceKey: PreferenceKey {
    static var defaultValue: [URL: CGRect] = [:]
    static func reduce(value: inout [URL: CGRect], nextValue: () -> [URL: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}

// MARK: - Custom Views (Player and Alert)

private struct PlayerView: View {
    let url: URL
    @Binding var videoToPlay: IdentifiableURL?
    var body: some View {
      CustomVideoPlayerContainer(videoURL: url)
        .persistentSystemOverlays(.hidden)
    }
}

private struct CustomTrashAlertView: View {
    @Binding var isPresented: Bool
    let onConfirm: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.55)
                .edgesIgnoringSafeArea(.all)
                .onTapGesture { isPresented = false }

            VStack(spacing: 8) {
                Image(systemName: "trash")
                    .font(.title2)
                    .foregroundStyle(Color.appHeart)
                    .padding(.top, 22)
                    .padding(.bottom, 4)

                Text("ごみ箱を空にしますか？")
                    .font(.headline)
                    .foregroundStyle(.primary)

                Text("この操作は取り消せません。")
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(Color.appTextSecondary)
                    .padding(.bottom, 16)

                Divider().background(Color.white.opacity(0.15))

                HStack(spacing: 0) {
                    Button {
                        onConfirm()
                        isPresented = false
                    } label: {
                        Text("空にする")
                            .fontWeight(.bold)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                    }
                    .foregroundStyle(Color.appHeart)

                    Color.white.opacity(0.15).frame(width: 0.5, height: 46)

                    Button {
                        isPresented = false
                    } label: {
                        Text("キャンセル")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                    }
                    .foregroundStyle(.primary)
                }
            }
            .frame(width: 290)
            .background(Color.appDarkElevated)
            .clipShape(RoundedRectangle(cornerRadius: AppTheme.radiusM, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: AppTheme.radiusM, style: .continuous).strokeBorder(AppTheme.cardStroke, lineWidth: 0.5))
        }
    }
}


struct VideoGridView: View {
    private enum DragSelectionState {
        case inactive, selecting, deselecting, scrolling
    }

    let albumType: AlbumType
    let albumName: String
    @ObservedObject var videoManager: LocalLibraryViewModel
    @EnvironmentObject var appSettings: AppSettings

    @State private var videoMetadatas: [VideoMetadata] = []
    @State private var showStorage = false
    @State private var storageText = "計算中…"
    @State private var hasLoaded = false
    @State private var videoToPlay: IdentifiableURL?

    @State private var showImportOptions = false
    @State private var showPhotoPicker = false
    @State private var showDocumentPicker = false

    @State private var showEmptyTrashAlert = false

    @State private var isSelectionMode = false
    @State private var selectedVideos = Set<URL>()

    @State private var sortOrder: SortOrder = .byDateAdded

    @State private var searchText = ""

    @State private var thumbnailFrames: [URL: CGRect] = [:]
    @State private var dragSelectedURLs = Set<URL>()
    @State private var dragSelectionMode: DragSelectionState = .inactive
    @GestureState private var dragValue: DragGesture.Value? = nil
    
    private let primaryDarkColor = Color.appDarkBackground
    private let accentGlowColor  = Color.appGold


    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private func adaptiveColumns(for width: CGFloat) -> [GridItem] {
        let count: Int
        if horizontalSizeClass == .regular {
            if width > 1100 { count = 7 }
            else if width > 900 { count = 6 }
            else if width > 600 { count = 5 }
            else { count = 4 }
        } else {
            count = 3
        }
        return Array(repeating: GridItem(.flexible(), spacing: 3), count: count)
    }

    private var filteredAndSortedVideos: [VideoMetadata] {
        let filtered: [VideoMetadata]
        if searchText.isEmpty {
            filtered = videoMetadatas
        } else {
            filtered = videoMetadatas.filter { $0.url.lastPathComponent.localizedCaseInsensitiveContains(searchText) }
        }
        
        switch sortOrder {
        case .byDateAdded:
            return filtered.sorted { $0.dateAdded > $1.dateAdded }
        case .byCreationDate:
            return filtered.sorted { ($0.creationDate ?? .distantPast) > ($1.creationDate ?? .distantPast) }
        case .byName:
            return filtered.sorted { $0.url.lastPathComponent < $1.url.lastPathComponent }
        case .byLengthDescending:
            return filtered.sorted { $0.duration > $1.duration }
        case .byLengthAscending:
            return filtered.sorted { $0.duration < $1.duration }
        }
    }

    private var allVideosSelected: Bool {
        !filteredAndSortedVideos.isEmpty && selectedVideos.count == filteredAndSortedVideos.count
    }

    var body: some View {
        ZStack {
            AppBackground()

            ZStack(alignment: .bottom) {
                if hasLoaded && filteredAndSortedVideos.isEmpty {
                    emptyStateView
                } else {
                    ScrollViewReader { proxy in
                        GeometryReader { geo in
                            ScrollView {
                                LazyVGrid(columns: adaptiveColumns(for: geo.size.width), spacing: 3) {
                                    ForEach(filteredAndSortedVideos) { metadata in
                                        thumbnailView(for: metadata)
                                            .id(metadata.id)
                                    }
                                }
                                .padding(.horizontal, 3)
                                .padding(.top, 3)
                                .padding(.bottom, isSelectionMode ? 110 : 12)
                            }
                            .onPreferenceChange(VideoThumbnailPreferenceKey.self) { frames in
                                self.thumbnailFrames = frames
                            }
                        }
                    }
                }

                if isSelectionMode {
                    if albumType == .trash {
                        restoreButton
                    } else {
                        deleteButton
                    }
                }
            }
            .sheet(isPresented: $showStorage) {
              NavigationStack {
                Form {
                  LabeledContent("動画数", value: "\(videoMetadatas.count)本")
                  LabeledContent("使用容量", value: storageText)
                  Text("不要な動画は選択して削除し，端末のアルバムでごみ箱を空にすると容量を確保できます．")
                    .foregroundStyle(.secondary)
                }
                .navigationTitle("ストレージ使用状況")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("完了") { showStorage = false } }
                .task {
                  let urls = videoMetadatas.map(\.url)
                  do {
                    let size = try await Task.detached(priority: .utility) {
                      try urls.reduce(Int64.zero) { sum, url in
                        let values = try url.resourceValues(forKeys: [.fileSizeKey])
                        return sum + Int64(values.fileSize ?? 0)
                      }
                    }.value
                    storageText = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
                  } catch { storageText = "取得できません" }
                }
              }.presentationDetents([.medium, .large])
            }
            .navigationTitle(isSelectionMode ? "\(selectedVideos.count)件を選択中" : albumName)
            .navigationBarTitleDisplayMode(albumName == "オフライン" ? .large : .inline)
            .searchable(text: $searchText, prompt: "ビデオを検索")
            .toolbar {
                toolbarContent()
            }
            .sheet(isPresented: $showPhotoPicker) {
                let importAlbumName = albumType == .all ? "マイアルバム" : albumName
                PhotoPicker(albumName: importAlbumName, videoManager: videoManager, onDismiss: loadVideos)
            }
            .sheet(isPresented: $showDocumentPicker) {
                let importAlbumName = albumType == .all ? "マイアルバム" : albumName
                DocumentPicker(albumName: importAlbumName, videoManager: videoManager, onDismiss: loadVideos)
            }
            .fullScreenCover(item: $videoToPlay) { identifiableUrl in
                PlayerView(url: identifiableUrl.url, videoToPlay: $videoToPlay)
            }
            .onAppear { videoManager.loadAlbums(); loadVideos() }
            .blur(radius: showEmptyTrashAlert ? 5 : 0)
            .disabled(showEmptyTrashAlert)
            .scrollDisabled(dragSelectionMode == .selecting || dragSelectionMode == .deselecting)
            .gesture(
                isSelectionMode ?
                DragGesture(minimumDistance: 5.0, coordinateSpace: .global)
                    .updating($dragValue) { value, state, _ in
                        state = value
                    }
                : nil
            )
            .onChange(of: dragValue) { oldValue, newValue in
                handleDragChange(from: oldValue, to: newValue)
            }
            .confirmationDialog("ビデオをインポート", isPresented: $showImportOptions, titleVisibility: .visible) {
                Button("写真ライブラリ") { showPhotoPicker = true }
                Button("ファイル") { showDocumentPicker = true }
                Button("キャンセル", role: .cancel) {}
            }

            if showEmptyTrashAlert {
                CustomTrashAlertView(isPresented: $showEmptyTrashAlert, onConfirm: emptyTrash)
            }
        }
        .arkAnimation(ArkMotion.standard, value: showEmptyTrashAlert)
        .arkAnimation(ArkMotion.standard, value: isSelectionMode)
    }

    // MARK: - Subviews

    /// 空のアルバム / 空のごみ箱の案内表示
    private var emptyStateView: some View {
        VStack(spacing: 18) {
            Image(systemName: albumType == .trash ? "trash" : "film.stack")
                .font(.system(size: 56, weight: .light))
                .foregroundStyle(Color.appIcon)

            Text(albumType == .trash ? "ごみ箱は空です" : "ビデオがありません")
                .font(.title3.weight(.bold))
                .foregroundStyle(.primary)

            if albumType != .trash {
                Text(searchText.isEmpty
                     ? "右上の＋ボタンから\n写真ライブラリやファイルを取り込めます"
                     : "「\(searchText)」に一致するビデオはありません")
                    .font(.subheadline)
                    .foregroundStyle(Color.appTextSecondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(5)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ToolbarContentBuilder
    private func toolbarContent() -> some ToolbarContent {
        ToolbarItem(placement: .navigationBarLeading) {
            if isSelectionMode {
                Button(allVideosSelected ? "選択を解除" : "すべて選択", action: toggleSelectAll)
                    .disabled(filteredAndSortedVideos.isEmpty)
                    .foregroundColor(Color.appIcon)
            }
        }
        
        ToolbarItem(placement: .navigationBarTrailing) {
            if isSelectionMode {
                Button("キャンセル", action: exitSelectionMode)
                    .foregroundColor(Color.appIcon)
            } else {
                HStack {
                    if albumType == .trash {
                        Button("ごみ箱を空にする") {
                            showEmptyTrashAlert = true
                        }.disabled(videoMetadatas.isEmpty)
                         .foregroundColor(.appHeart)
                    } else {
                        Button(action: { showImportOptions = true }) {
                            Image(systemName: "plus")
                                .foregroundColor(Color.appIcon)
                        }
                        Menu { menuContent } label: {
                            Image(systemName: "ellipsis.circle")
                                .foregroundColor(Color.appIcon)
                        }
                        Button("選択") { isSelectionMode = true }
                            .disabled(videoMetadatas.isEmpty)
                            .foregroundColor(Color.appIcon)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var deleteButton: some View {
        Button(action: { Haptics.warning(); deleteSelectedVideos() }) {
            Label("\(selectedVideos.count)件を削除", systemImage: "trash")
                .font(.headline.weight(.semibold))
                .padding(.vertical, 15)
                .frame(maxWidth: .infinity)
                .background(selectedVideos.isEmpty ? Color.appControl : Color.appHeart)
                .foregroundStyle(selectedVideos.isEmpty ? Color.appTextTertiary : Color.appOnDestructive)
                .clipShape(Capsule())
        }
        .buttonStyle(PressableCardStyle(scale: 0.97))
        .disabled(selectedVideos.isEmpty)
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(Color.appDarkSurface)
        .overlay(Rectangle().frame(height: 0.5).foregroundStyle(Color.appSeparator), alignment: .top)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    @ViewBuilder
    private var restoreButton: some View {
        Button(action: { Haptics.success(); restoreSelectedVideos() }) {
            Label("\(selectedVideos.count)件を元に戻す", systemImage: "arrow.uturn.backward")
                .font(.headline.weight(.semibold))
                .padding(.vertical, 15)
                .frame(maxWidth: .infinity)
                .background(selectedVideos.isEmpty ? Color.appControl : Color.appGold)
                .foregroundStyle(selectedVideos.isEmpty ? Color.appTextTertiary : Color.appOnBlueAccent)
                .clipShape(Capsule())
        }
        .buttonStyle(PressableCardStyle(scale: 0.97))
        .disabled(selectedVideos.isEmpty)
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(Color.appDarkSurface)
        .overlay(Rectangle().frame(height: 0.5).foregroundStyle(Color.appSeparator), alignment: .top)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    @ViewBuilder
    private var menuContent: some View {
        Picker("並べ替え", selection: $sortOrder) {
            ForEach(SortOrder.allCases) { order in
                Text(order.rawValue).tag(order)
            }
        }
        
        Divider()
        
        if albumName == "オフライン" {
          Button("ストレージ使用状況") { showStorage = true }
        }
        Picker("サムネイル", selection: $appSettings.thumbnailOption) {
            ForEach(ThumbnailOption.allCases) { option in
                Text(option.description).tag(option)
            }
        }
    }

    @ViewBuilder
    private func thumbnailView(for metadata: VideoMetadata) -> some View {
        let isSelected = selectedVideos.contains(metadata.url)

        ZStack(alignment: .topTrailing) {
            LocalVideoThumbnailView(url: metadata.url)
                .contextMenu {
                    if albumType == .trash {
                        Button { restoreSingleVideo(at: metadata.url) } label: { Label("元に戻す", systemImage: "arrow.uturn.backward") }
                    } else {
                        Button(role: .destructive) { deleteSingleVideo(at: metadata.url) } label: { Label("削除", systemImage: "trash") }
                    }
                }

            if isSelectionMode && isSelected {
                Color.black.opacity(0.35)
            }

            if isSelectionMode {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(isSelected ? Color.appGold : .white)
                    .symbolEffect(.bounce, value: isSelected)
                    .padding(6)
                    .background(
                        Group {
                            if !isSelected {
                                Color.black.opacity(0.5).clipShape(Circle())
                            }
                        }
                    )
                    .offset(x: -2, y: 2)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: AppTheme.radiusS, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.radiusS, style: .continuous)
                .strokeBorder(isSelectionMode && isSelected ? Color.appGold : Color.white.opacity(0.06),
                              lineWidth: isSelectionMode && isSelected ? 2 : 0.5)
        )
        .scaleEffect(isSelectionMode && isSelected ? 0.94 : 1.0)
        .arkAnimation(ArkMotion.standard, value: isSelected)
        .contentShape(Rectangle())
        .onTapGesture {
            if isSelectionMode {
                Haptics.soft()
                toggleSelection(for: metadata.url)
            } else {
                self.videoToPlay = IdentifiableURL(url: metadata.url)
            }
        }
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: VideoThumbnailPreferenceKey.self,
                    value: [metadata.url: geo.frame(in: .global)]
                )
            }
        )
    }

    // MARK: - Logic
    
    private func handleDragChange(from oldValue: DragGesture.Value?, to newValue: DragGesture.Value?) {
        guard let value = newValue else {
            dragSelectionMode = .inactive
            dragSelectedURLs.removeAll()
            return
        }

        if oldValue == nil {
            if abs(value.translation.width) > abs(value.translation.height) {
                guard let url = thumbnailFrames.first(where: { $1.contains(value.startLocation) })?.key else {
                    dragSelectionMode = .scrolling
                    return
                }
                dragSelectionMode = selectedVideos.contains(url) ? .deselecting : .selecting
            } else {
                dragSelectionMode = .scrolling
            }
        }

        if dragSelectionMode == .selecting || dragSelectionMode == .deselecting {
            processDragSelection(location: value.location, isAdding: dragSelectionMode == .selecting)
        }
    }

    private func processDragSelection(location: CGPoint, isAdding: Bool) {
        guard let url = thumbnailFrames.first(where: { $1.contains(location) })?.key else { return }
        guard !dragSelectedURLs.contains(url) else { return }
        
        dragSelectedURLs.insert(url)
        
        if isAdding {
            selectedVideos.insert(url)
        } else {
            selectedVideos.remove(url)
        }
    }

    private func toggleSelectAll() {
        if allVideosSelected {
            selectedVideos.removeAll()
        } else {
            selectedVideos = Set(filteredAndSortedVideos.map { $0.url })
        }
    }

    private func toggleSelection(for url: URL) {
        if selectedVideos.contains(url) {
            selectedVideos.remove(url)
        } else {
            selectedVideos.insert(url)
        }
    }

    private func exitSelectionMode() {
        isSelectionMode = false
        selectedVideos.removeAll()
    }

    private func deleteSelectedVideos() {
        withArkAnimation {
            for url in selectedVideos {
                if albumType == .trash {
                    videoManager.deletePermanently(url: url)
                } else {
                    videoManager.moveVideoToTrash(url: url)
                }
            }
            exitSelectionMode()
            loadVideos()
        }
    }

    private func deleteSingleVideo(at url: URL) {
        withArkAnimation {
            if albumType == .trash {
                videoManager.deletePermanently(url: url)
            } else {
                videoManager.moveVideoToTrash(url: url)
            }
            loadVideos()
        }
    }

    private func restoreSelectedVideos() {
        withArkAnimation {
            for url in selectedVideos {
                videoManager.restoreVideoFromTrash(url: url)
            }
            exitSelectionMode()
            loadVideos()
        }
    }

    private func restoreSingleVideo(at url: URL) {
        withArkAnimation {
            videoManager.restoreVideoFromTrash(url: url)
            loadVideos()
        }
    }

    private func loadVideos() {
        Task {
            let urls = await videoManager.fetchVideos(for: albumType)
            var metadatas: [VideoMetadata] = []
            for url in urls {
                do {
                    let resourceValues = try url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
                    let asset = AVURLAsset(url: url)
                    
                    let duration = try? await asset.load(.duration)
                    let durationInSeconds = duration?.seconds ?? 0
                    
                    var creationDate: Date?
                    if #available(iOS 15.0, *) {
                        creationDate = try? await asset.load(.creationDate)?.dateValue
                    } else {
                        creationDate = resourceValues.creationDate
                    }
                    
                    metadatas.append(VideoMetadata(url: url,
                                                   dateAdded: resourceValues.contentModificationDate ?? .distantPast,
                                                   creationDate: creationDate,
                                                   duration: durationInSeconds))
                } catch {
                    print("Error loading metadata for \(url.lastPathComponent): \(error)")
                }
            }
            self.videoMetadatas = metadatas
            self.hasLoaded = true
        }
    }

    private func emptyTrash() {
        Task {
            await videoManager.emptyTrash()
            loadVideos()
        }
    }
}
