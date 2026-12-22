import SwiftUI
import MediaServerKit

struct AlbumListView: View {
    @StateObject private var videoManager = LocalLibraryViewModel()
    @EnvironmentObject var serverBrowser: ServerBrowser

    @EnvironmentObject var serverManager: ServerConnectionViewModel
    @EnvironmentObject private var offlineStore: OfflineAlbumStore
    @ObservedObject private var favorites = FavoritesManager.shared
    @ObservedObject private var shortsFavorites = ShortsFavoritesManager.shared
    /// スマートアルバムの一覧（HR0101/ArkServer#121）。
    @ObservedObject private var metadata = MediaMetadataManager.shared

    /// スマートアルバムの作成・編集シートの対象。
    private struct SmartAlbumEditorTarget: Identifiable {
        let id = UUID()
        let rule: SmartAlbumRule?
    }
    @State private var smartAlbumEditorTarget: SmartAlbumEditorTarget?
    @State private var smartAlbumToDelete: SmartAlbumRule?
    
    @State private var stepUp = false
    @State private var newAlbumName = ""
    @State private var isShowingCreateAlbumAlert = false
    @State private var albumToDelete: String?
    @State private var isShowingDeleteConfirmAlert = false

    @State private var isShowingCreateServerAlbumAlert = false
    @State private var newServerAlbumName = ""
    @State private var newServerAlbumType = "video"
    @State private var isUploadingAction = false

    @State private var isShowingPINPrompt = false
    var localOnly = false
    @State private var searchText = ""
    private var matches: [RemoteAlbumInfo] {
      serverManager.albums.filter { searchText.isEmpty || $0.name.localizedCaseInsensitiveContains(searchText) }
    }

    @State private var showShutdownConfirm = false

    /// ローカルアルバムの動画本数キャッシュ（カバー取得時に更新）
    @State private var localCounts: [String: Int] = [:]

    @AppStorage("isListViewMode") private var isListViewMode = false

    private let specialAlbums: [(type: AlbumType, name: String, icon: String)] = [
        (.all, "すべてのビデオ", "square.stack"),
        (.trash, "ごみ箱", "trash")
    ]

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private func albumColumns(for width: CGFloat) -> [GridItem] {
        let count: Int
        if horizontalSizeClass == .regular {
            if width > 1100 { count = 5 }
            else if width > 800 { count = 4 }
            else { count = 3 }
        } else {
            count = 2
        }
        return Array(repeating: GridItem(.flexible(), spacing: 16), count: count)
    }

    @ViewBuilder var body: some View {
      if localOnly { content } else { NavigationStack { content } }
    }

    /// 引っ張って更新したとき。端末のアルバムは読み直し，サーバーのアルバムは取り直す．
    /// （content の modifier の連なりに直接書くと，CI の Xcode で型の推論が時間切れになるため，切り出した）
    private func refresh() async {
        if localOnly {
            videoManager.loadAlbums()
        } else if let address = serverManager.currentAddress {
            await serverManager.fetchAlbums(serverAddress: address)
        }
    }

    /// 右上の表示切り替えと作成メニュー．
    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .navigationBarTrailing) {
            HStack(spacing: 16) {
                Button(action: {
                    Haptics.light()
                    withArkAnimation(ArkMotion.snappy) { isListViewMode.toggle() }
                }) {
                    Image(systemName: isListViewMode ? "square.grid.2x2" : "list.bullet")
                        .foregroundStyle(Color.appIcon)
                        .contentTransition(.symbolEffect(.replace))
                }

                Menu {
                    if localOnly { Button("端末に作成") { isShowingCreateAlbumAlert = true } }
                    if !localOnly, serverManager.server?.address != nil {
                        Button("サーバーに作成") { isShowingCreateServerAlbumAlert = true }
                        Button("スマートアルバムを作成") { smartAlbumEditorTarget = SmartAlbumEditorTarget(rule: nil) }
                    }
                } label: {
                    Image(systemName: "plus")
                        .foregroundStyle(Color.appIcon)
                }
            }
        }
    }

    /// 一覧の画面．modifier の連なりが長いと，CI の Xcode で型の推論が時間切れになるので，
    /// 本体・確認のアラート・シートの 3 つに分けて組み立てる．
    private var content: some View {
        contentWithAlerts
            .sheet(isPresented: $stepUp) { PINAuthSheet(stepUp: true) }
            .sheet(isPresented: $isShowingPINPrompt) { PINAuthSheet(stepUp: false) }
            .sheet(item: $smartAlbumEditorTarget) { target in
                SmartAlbumEditorSheet(initialRule: target.rule) { rule in
                    metadata.upsertSmartAlbum(rule)
                }
            }
            .alert(
                "スマートアルバムを削除",
                isPresented: Binding(get: { smartAlbumToDelete != nil }, set: { if !$0 { smartAlbumToDelete = nil } }),
                presenting: smartAlbumToDelete
            ) { rule in
                Button("削除", role: .destructive) { metadata.deleteSmartAlbum(id: rule.id) }
                Button("キャンセル", role: .cancel) {}
            } message: { rule in
                Text("「\(rule.name)」を削除しますか？\n中のメディアは消えません。")
            }
            .onAppear {
                videoManager.loadAlbums()
            }
    }

    /// 一覧の本体．タイトル・検索・引っ張って更新・ツールバーまで．
    private var listContent: some View {
        ZStack {
            AppBackground()

            GeometryReader { geo in
                ScrollView {
                    VStack(spacing: 36) {
                        if localOnly { localSection(width: geo.size.width) }
                        else { serverSection(width: geo.size.width) }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 24)
                }
            }
        }
        .navigationTitle(localOnly ? "端末のアルバム" : "ファイル")
        .searchable(text: $searchText, prompt: "ライブラリを検索")
        .refreshable { await refresh() }
        .toolbar { toolbarContent }
    }

    /// 作成・削除・サーバー停止の確認のアラート．
    private var contentWithAlerts: some View {
        listContent
            .alert("ローカルアルバム", isPresented: $isShowingCreateAlbumAlert) {
                TextField("アルバム名", text: $newAlbumName)
                Button("作成", action: createAlbum)
                Button("キャンセル", role: .cancel) {}
            }
            .alert("サーバーアルバム", isPresented: $isShowingCreateServerAlbumAlert) {
                TextField("アルバム名", text: $newServerAlbumName)
                Button("動画アルバムとして作成") { createServerAlbum(type: "video") }
                Button("画像アルバムとして作成") { createServerAlbum(type: "photo") }
                Button("キャンセル", role: .cancel) {}
            }
            .alert("アルバムを削除", isPresented: $isShowingDeleteConfirmAlert, presenting: albumToDelete) { album in
                Button("削除", role: .destructive) {
                    videoManager.deleteAlbum(name: album)
                }
                Button("キャンセル", role: .cancel) {}
            } message: { album in
                Text("「\(album)」を削除しますか？\nこの操作は取り消せません。")
            }
            .alert("サーバーを停止しますか？", isPresented: $showShutdownConfirm) {
                Button("キャンセル", role: .cancel) {}
                Button("停止する", role: .destructive) {
                    if let address = serverManager.server?.address {
                        shutdownServer(serverAddress: address)
                    }
                }
            } message: {
                Text("Mac側のサーバーアプリを終了します。再起動するにはMacを直接操作する必要があります。")
            }
    }

    // MARK: - Local Section
    @ViewBuilder
    private func localSection(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            SectionHeaderView(title: "ローカルライブラリ", icon: "iphone")

            if isListViewMode {
                LazyVStack(spacing: 12) {
                    ForEach(specialAlbums, id: \.type) { album in
                        localListRow(type: album.type, name: album.name, icon: album.icon)
                    }
                    ForEach(videoManager.albums.filter { searchText.isEmpty || $0.localizedCaseInsensitiveContains(searchText) }, id: \.self) { albumName in
                        localListRow(type: .user(albumName), name: albumName, icon: "folder")
                    }
                }
            } else {
                LazyVGrid(columns: albumColumns(for: width), spacing: 16) {
                    ForEach(specialAlbums, id: \.type) { album in
                        localGridCell(type: album.type, name: album.name, icon: album.icon)
                    }
                    ForEach(videoManager.albums.filter { searchText.isEmpty || $0.localizedCaseInsensitiveContains(searchText) }, id: \.self) { albumName in
                        localGridCell(type: .user(albumName), name: albumName, icon: "folder")
                    }
                }
            }
        }
    }

    // MARK: - Server Section
    @ViewBuilder
    private func serverSection(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            if let server = serverManager.server, let address = server.address {
                SectionHeaderView(
                    title: server.name,
                    icon: "macmini",
                    accessory: AnyView(
                        HStack(spacing: 14) {
                            if !serverManager.authRequired { LiveIndicator() }
                            // 確認アラートが入るので、赤で目立たせず、他のアイコンと同じ控えめな線にする。
                            Button(action: { showShutdownConfirm = true }) {
                                Image(systemName: "power")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(Color.appTextSecondary)
                                    .frame(width: 34, height: 34)
                                    .background(Color.appControl, in: Circle())
                                    .minimumTapTarget()
                            }
                            .accessibilityLabel("サーバーを停止")
                        }
                    )
                )

                if serverManager.authRequired {
                    serverLockCard
                } else if serverManager.isLoading {
                    loadingSkeleton(width: width)
                } else if let errorMessage = serverManager.errorMessage {
                    statusCard(icon: "exclamationmark.triangle", title: "接続エラー", message: errorMessage) {
                        Haptics.light()
                        Task { await serverManager.fetchAlbums(serverAddress: address) }
                    }
                } else {
                    let libraryAlbums = matches.filter { $0.name == "ALL VIDEOS" || $0.name == "ALL PHOTOS" }
                    let videoAlbums = matches.filter { ($0.type == "video" || $0.type == nil) && $0.name != "ALL VIDEOS" && $0.name != "ALL PHOTOS" }
                    let photoAlbums = matches.filter { $0.type == "photo" && $0.name != "ALL VIDEOS" && $0.name != "ALL PHOTOS" }
                    // 動画アルバムも「/」区切りの名前から階層ツリーを組む（写真と同じ扱い）。
                    let videoAlbumNodes = buildRemoteAlbumTree(from: videoAlbums)
                    let photoAlbumNodes = buildRemoteAlbumTree(from: photoAlbums)

                    if !searchText.isEmpty {
                      ForEach(matches) { album in
                        serverListRow(album: album, address: address, icon: "folder")
                      }
                      MediaSearchResults(address: address, query: searchText, hasAlbums: !matches.isEmpty)
                        .id(address)
                    } else if isListViewMode {
                        LazyVStack(spacing: 12) {
                            virtualListRow(title: "お気に入り", icon: "heart", albumID: "FAVORITES", address: address, count: favorites.ids.count)
                            virtualListRow(title: "お気に入りショート", icon: "play.rectangle", albumID: "SHORTS_FAVORITES", address: address, count: shortsFavorites.clips.count)
                            virtualListRow(title: "再生履歴", icon: "clock.arrow.circlepath", albumID: "HISTORY", address: address, count: nil)
                            smartAlbumListRows(address: address)
                            ForEach(libraryAlbums) { album in
                                let isPhoto = album.name == "ALL PHOTOS"
                                serverListRow(album: album, address: address, icon: isPhoto ? "photo.on.rectangle" : "film.stack")
                            }
                            ForEach(videoAlbumNodes) { node in
                                serverListNodeRow(node: node, address: address, leafIcon: "film.stack", folderColor: .appTextSecondary)
                            }
                            ForEach(photoAlbumNodes) { node in
                                serverListNodeRow(node: node, address: address, leafIcon: "photo.on.rectangle", folderColor: .appTextSecondary)
                            }
                        }
                    } else {
                        LazyVGrid(columns: albumColumns(for: width), spacing: 16) {
                            virtualGridCell(title: "お気に入り", icon: "heart", albumID: "FAVORITES", address: address, count: favorites.ids.count)
                            virtualGridCell(title: "お気に入りショート", icon: "play.rectangle", albumID: "SHORTS_FAVORITES", address: address, count: shortsFavorites.clips.count)
                            virtualGridCell(title: "再生履歴", icon: "clock.arrow.circlepath", albumID: "HISTORY", address: address, count: nil)
                            smartAlbumGridCells(address: address)
                            ForEach(libraryAlbums) { album in
                                let isPhoto = album.name == "ALL PHOTOS"
                                serverGridCell(album: album, address: address, icon: isPhoto ? "photo.on.rectangle" : "film.stack")
                            }
                            ForEach(videoAlbumNodes) { node in
                                serverGridNodeCell(node: node, address: address, leafIcon: "film.stack", folderColor: .appTextSecondary)
                            }
                            ForEach(photoAlbumNodes) { node in
                                serverGridNodeCell(node: node, address: address, leafIcon: "photo.on.rectangle", folderColor: .appTextSecondary)
                            }
                        }
                    }
                }
            } else {
                SectionHeaderView(title: "Mac サーバー", icon: "macmini")
                serverSearchingCard
            }
        }
    }

    // MARK: - サーバー探索中カード
    private var serverSearchingCard: some View {
        ServerSearchStatusView()
    }

    // MARK: - サーバーロックカード (PIN認証要求時)
    private var serverLockCard: some View {
        NoticeCard(
            icon: "lock",
            title: "このサーバーは保護されています",
            message: "接続するにはPINが必要です。",
            actionTitle: "PINを入力"
        ) {
            isShowingPINPrompt = true
        }
    }

    // MARK: - 状態表示カード
    private func statusCard(icon: String, title: String, message: String, onRetry: (() -> Void)? = nil) -> some View {
        NoticeCard(
            icon: icon,
            title: title,
            message: message,
            tone: .caution,
            actionTitle: onRetry == nil ? nil : "再試行",
            actionIcon: "arrow.clockwise",
            action: onRetry
        )
    }

    // MARK: - スケルトンローディング
    private func loadingSkeleton(width: CGFloat) -> some View {
        LazyVGrid(columns: albumColumns(for: width), spacing: 16) {
            ForEach(0..<4, id: \.self) { _ in
                SkeletonCard()
                    .aspectRatio(1, contentMode: .fit)
            }
        }
    }

    // MARK: - ローカル用コンポーネント
    private func localListRow(type: AlbumType, name: String, icon: String) -> some View {
        NavigationLink(destination: VideoGridView(albumType: type, albumName: name, videoManager: videoManager)) {
            HStack(spacing: 16) {
                LocalAlbumCoverView(albumType: type, videoManager: videoManager, icon: icon,
                                    color: type == .trash ? .gray : .appTextSecondary,
                                    onCount: { localCounts[type.id] = $0 })
                    .frame(width: 64, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: AppTheme.radiusS, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: AppTheme.radiusS, style: .continuous).strokeBorder(AppTheme.cardStroke, lineWidth: 0.5))

                VStack(alignment: .leading, spacing: 4) {
                    Text(name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.appIcon)
                    if let count = localCounts[type.id] {
                        Text("\(count) 本")
                            .font(.caption.weight(.medium).monospacedDigit())
                            .foregroundStyle(Color.appTextSecondary)
                    }
                }

                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.appTextTertiary)
            }
            .padding(12)
            .glassCard(cornerRadius: AppTheme.radiusM)
        }
        .buttonStyle(PressableCardStyle(scale: 0.98))
        .contextMenu {
            if case .user(let albumName) = type {
                Button(role: .destructive) {
                    self.albumToDelete = albumName
                    self.isShowingDeleteConfirmAlert = true
                } label: { Label("削除", systemImage: "trash") }
            }
        }
    }

    private func localGridCell(type: AlbumType, name: String, icon: String) -> some View {
        NavigationLink(destination: VideoGridView(albumType: type, albumName: name, videoManager: videoManager)) {
            LocalAlbumCoverView(albumType: type, videoManager: videoManager, icon: icon,
                                color: type == .trash ? .gray : .appTextSecondary,
                                onCount: { localCounts[type.id] = $0 },
                                withScrim: true)
                .aspectRatio(1, contentMode: .fill)
                .frame(minWidth: 0, maxWidth: .infinity)
                .overlay(alignment: .bottomLeading) {
                    Text(name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.appIcon)
                        .lineLimit(1)
                        .padding(12)
                }
                .overlay(alignment: .topTrailing) {
                    if let count = localCounts[type.id] {
                        CountBadge(count: count)
                            .padding(10)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: AppTheme.radiusL, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: AppTheme.radiusL, style: .continuous).strokeBorder(AppTheme.cardStroke, lineWidth: 0.5))
        }
        .buttonStyle(PressableCardStyle())
        .contextMenu {
            if case .user(let albumName) = type {
                Button(role: .destructive) {
                    self.albumToDelete = albumName
                    self.isShowingDeleteConfirmAlert = true
                } label: { Label("削除", systemImage: "trash") }
            }
        }
    }

    // MARK: - サーバー用コンポーネント
    /// 端末に保存する・外す（#132）。全件の仮想アルバムは大きすぎるので出さない。
    @ViewBuilder
    private func offlineMenuButton(album: RemoteAlbumInfo, address: String) -> some View {
        if offlineStore.isSaved(album.id) {
            Button { offlineStore.remove(album.id) } label: {
                Label("端末から外す", systemImage: "arrow.down.circle.dotted")
            }
        } else {
            Button { offlineStore.save(album, serverAddress: address) } label: {
                Label("端末に保存", systemImage: "arrow.down.circle")
            }
        }
    }

    private func serverListRow(album: RemoteAlbumInfo, address: String, icon: String, displayName: String? = nil) -> some View {
        NavigationLink(destination: RemoteVideoListView(serverName: album.name, serverAddress: address, albumID: album.id, allServerAlbums: serverManager.albums)) {
            HStack(spacing: 16) {
                ServerAlbumCoverView(serverAddress: address, coverVideoID: album.coverVideoID, icon: icon, color: .appTextSecondary)
                    .frame(width: 64, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: AppTheme.radiusS, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: AppTheme.radiusS, style: .continuous).strokeBorder(AppTheme.cardStroke, lineWidth: 0.5))

                VStack(alignment: .leading, spacing: 4) {
                    Text(displayName ?? album.libraryTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.appIcon)
                    Text("\(album.videoCount) 項目")
                        .font(.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(Color.appTextSecondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.appTextTertiary)
            }
            .padding(12)
            .glassCard(cornerRadius: AppTheme.radiusM)
        }
        .buttonStyle(PressableCardStyle(scale: 0.98))
        .contextMenu {
            if album.name != "ALL VIDEOS" && album.name != "ALL PHOTOS" {
                offlineMenuButton(album: album, address: address)
                Button(role: .destructive) {
                    deleteServerAlbum(album: album, address: address)
                } label: { Label("削除", systemImage: "trash") }
            }
        }
    }

    private func serverGridCell(album: RemoteAlbumInfo, address: String, icon: String, displayName: String? = nil) -> some View {
        NavigationLink(destination: RemoteVideoListView(serverName: album.name, serverAddress: address, albumID: album.id, allServerAlbums: serverManager.albums)) {
            ServerAlbumCoverView(serverAddress: address, coverVideoID: album.coverVideoID, icon: icon, color: .appTextSecondary, withScrim: true)
                .aspectRatio(1, contentMode: .fill)
                .frame(minWidth: 0, maxWidth: .infinity)
                .overlay(alignment: .bottomLeading) {
                    Text(displayName ?? album.libraryTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.appIcon)
                        .lineLimit(1)
                        .padding(12)
                }
                .overlay(alignment: .topTrailing) {
                    CountBadge(count: album.videoCount)
                        .padding(10)
                }
                .clipShape(RoundedRectangle(cornerRadius: AppTheme.radiusL, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: AppTheme.radiusL, style: .continuous).strokeBorder(AppTheme.cardStroke, lineWidth: 0.5))
        }
        .buttonStyle(PressableCardStyle())
        .contextMenu {
            if album.name != "ALL VIDEOS" && album.name != "ALL PHOTOS" {
                offlineMenuButton(album: album, address: address)
                Button(role: .destructive) {
                    deleteServerAlbum(album: album, address: address)
                } label: { Label("削除", systemImage: "trash") }
            }
        }
    }

    @ViewBuilder
    private func serverListNodeRow(node: AlbumNode, address: String, leafIcon: String, folderColor: Color) -> some View {
        if let children = node.children, !children.isEmpty {
            serverFolderListRow(node: node, children: children, address: address, leafIcon: leafIcon, folderColor: folderColor)
        } else if let album = node.album {
            serverListRow(album: album, address: address, icon: leafIcon, displayName: node.name)
        }
    }

    @ViewBuilder
    private func serverGridNodeCell(node: AlbumNode, address: String, leafIcon: String, folderColor: Color) -> some View {
        if let children = node.children, !children.isEmpty {
            serverFolderGridCell(node: node, children: children, address: address, leafIcon: leafIcon, folderColor: folderColor)
        } else if let album = node.album {
            serverGridCell(album: album, address: address, icon: leafIcon, displayName: node.name)
        }
    }

    private func serverFolderListRow(node: AlbumNode, children: [AlbumNode], address: String, leafIcon: String, folderColor: Color) -> some View {
        NavigationLink(destination: RemoteAlbumFolderView(title: node.name, serverAddress: address, parentAlbum: node.album, nodes: children, allAlbums: serverManager.albums, icon: leafIcon, color: folderColor)) {
            HStack(spacing: 16) {
                ServerFolderCoverView(serverAddress: address, coverVideoID: node.coverVideoID, color: folderColor)
                    .frame(width: 64, height: 64)
                    .overlay(alignment: .topLeading) {
                        FolderBadge()
                            .padding(4)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: AppTheme.radiusS, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: AppTheme.radiusS, style: .continuous).strokeBorder(AppTheme.cardStroke, lineWidth: 0.5))

                VStack(alignment: .leading, spacing: 4) {
                    Text(node.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.appIcon)
                    Text("\(node.totalVideoCount) 項目")
                        .font(.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(Color.appTextSecondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.appTextTertiary)
            }
            .padding(12)
            .glassCard(cornerRadius: AppTheme.radiusM)
        }
        .buttonStyle(PressableCardStyle(scale: 0.98))
    }

    private func serverFolderGridCell(node: AlbumNode, children: [AlbumNode], address: String, leafIcon: String, folderColor: Color) -> some View {
        NavigationLink(destination: RemoteAlbumFolderView(title: node.name, serverAddress: address, parentAlbum: node.album, nodes: children, allAlbums: serverManager.albums, icon: leafIcon, color: folderColor)) {
            ServerFolderCoverView(serverAddress: address, coverVideoID: node.coverVideoID, color: folderColor, withScrim: true)
            .aspectRatio(1, contentMode: .fill)
            .frame(minWidth: 0, maxWidth: .infinity)
            .overlay(alignment: .bottomLeading) {
                Text(node.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.appIcon)
                    .lineLimit(1)
                    .padding(12)
            }
            .overlay(alignment: .topLeading) {
                FolderBadge()
                    .padding(10)
            }
            .overlay(alignment: .topTrailing) {
                CountBadge(count: node.totalVideoCount)
                    .padding(10)
            }
            .clipShape(RoundedRectangle(cornerRadius: AppTheme.radiusL, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: AppTheme.radiusL, style: .continuous).strokeBorder(AppTheme.cardStroke, lineWidth: 0.5))
        }
        .buttonStyle(PressableCardStyle())
    }

    private func buildRemoteAlbumTree(from albums: [RemoteAlbumInfo]) -> [AlbumNode] {
        final class NodeBuilder {
            let id: String
            let name: String
            var album: RemoteAlbumInfo?
            var children: [String: NodeBuilder] = [:]

            init(id: String, name: String) {
                self.id = id
                self.name = name
            }

            func makeNode() -> AlbumNode {
                AlbumNode(
                    id: id,
                    name: name,
                    album: album,
                    children: children.isEmpty ? nil : children.values
                        .map { $0.makeNode() }
                        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                )
            }
        }

        let root = NodeBuilder(id: "root", name: "root")

        for album in albums {
            let parts = album.name
                .components(separatedBy: "/")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !parts.isEmpty else { continue }

            var current = root
            var currentPath = ""

            for (index, part) in parts.enumerated() {
                currentPath += (currentPath.isEmpty ? "" : "/") + part
                if current.children[part] == nil {
                    current.children[part] = NodeBuilder(id: currentPath, name: part)
                }
                current = current.children[part]!

                if index == parts.count - 1 {
                    current.album = album
                }
            }
        }

        // メディアが1件も無いノード（空アルバム／中身が全部空のフォルダ）は落とす。
        // Mac サーバー側と同じく「空アルバムは表示しない」をスマホUIにも反映する。
        func removingEmpty(_ node: AlbumNode) -> AlbumNode? {
            let keptChildren = (node.children ?? []).compactMap { removingEmpty($0) }
            let ownCount = node.album?.videoCount ?? 0
            if ownCount == 0 && keptChildren.isEmpty { return nil }
            var copy = node
            copy.children = keptChildren.isEmpty ? nil : keptChildren
            return copy
        }

        return root.children.values
            .map { $0.makeNode() }
            .compactMap { removingEmpty($0) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    // MARK: - 仮想アルバム (お気に入り・再生履歴)
    /// 写真を持たない仮想アルバムのタイル。面は平らな単色、記号は線の細い無彩色（色や光沢は付けない）。
    private func virtualGridCell(title: String, icon: String, albumID: String, address: String, count: Int?) -> some View {
        NavigationLink(destination: RemoteVideoListView(serverName: title, serverAddress: address, albumID: albumID, allServerAlbums: serverManager.albums)) {
            ZStack {
                Color.appDarkSurface
                Image(systemName: icon)
                    .font(.system(size: 44, weight: .ultraLight))
                    .foregroundStyle(Color.appTextTertiary)
            }
            .aspectRatio(1, contentMode: .fill)
            .frame(minWidth: 0, maxWidth: .infinity)
            .overlay(alignment: .bottomLeading) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.appIcon)
                    .lineLimit(1)
                    .padding(12)
            }
            .overlay(alignment: .topTrailing) {
                if let count = count {
                    CountBadge(count: count)
                        .padding(10)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: AppTheme.radiusL, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: AppTheme.radiusL, style: .continuous).strokeBorder(AppTheme.cardStroke, lineWidth: 0.5))
        }
        .buttonStyle(PressableCardStyle())
    }

    private func virtualListRow(title: String, icon: String, albumID: String, address: String, count: Int?) -> some View {
        NavigationLink(destination: RemoteVideoListView(serverName: title, serverAddress: address, albumID: albumID, allServerAlbums: serverManager.albums)) {
            HStack(spacing: 16) {
                ZStack {
                    Color.appDarkElevated
                    Image(systemName: icon)
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(Color.appTextSecondary)
                }
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: AppTheme.radiusS, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: AppTheme.radiusS, style: .continuous).strokeBorder(AppTheme.cardStroke, lineWidth: 0.5))

                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.appIcon)
                    if let count = count {
                        Text("\(count) 項目")
                            .font(.caption.weight(.medium).monospacedDigit())
                            .foregroundStyle(Color.appTextSecondary)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.appTextTertiary)
            }
            .padding(12)
            .glassCard(cornerRadius: AppTheme.radiusM)
        }
        .buttonStyle(PressableCardStyle(scale: 0.98))
    }

    // MARK: - スマートアルバム（HR0101/ArkServer#121）
    /// 規則で絞り込む仮想アルバム。長押しで編集・削除できる。
    private func smartAlbumListRows(address: String) -> some View {
        ForEach(metadata.smartAlbums) { rule in
            virtualListRow(title: rule.name, icon: "sparkles.rectangle.stack", albumID: rule.virtualAlbumID, address: address, count: nil)
                .contextMenu { smartAlbumMenu(rule) }
        }
    }

    private func smartAlbumGridCells(address: String) -> some View {
        ForEach(metadata.smartAlbums) { rule in
            virtualGridCell(title: rule.name, icon: "sparkles.rectangle.stack", albumID: rule.virtualAlbumID, address: address, count: nil)
                .contextMenu { smartAlbumMenu(rule) }
        }
    }

    @ViewBuilder
    private func smartAlbumMenu(_ rule: SmartAlbumRule) -> some View {
        Text(rule.summary)
        Button {
            smartAlbumEditorTarget = SmartAlbumEditorTarget(rule: rule)
        } label: { Label("編集", systemImage: "pencil") }
        Button(role: .destructive) {
            smartAlbumToDelete = rule
        } label: { Label("削除", systemImage: "trash") }
    }

    // MARK: - Actions
    private func createAlbum() {
        if !newAlbumName.isEmpty {
            videoManager.createAlbum(name: newAlbumName)
            newAlbumName = ""
        }
    }
    private func createServerAlbum(type: String) {
        guard !newServerAlbumName.isEmpty, let address = serverManager.server?.address else { return }
        Task {
            isUploadingAction = true
            _ = try? await ServerAPI.createAlbum(serverAddress: address, name: newServerAlbumName, type: type)
            await serverManager.fetchAlbums(serverAddress: address)
            isUploadingAction = false
            newServerAlbumName = ""
        }
    }
    private func deleteServerAlbum(album: RemoteAlbumInfo, address: String) {
        Task {
            do {
              guard try await ServerAPI.deleteAlbum(serverAddress: address, albumID: album.id) else {
                serverManager.errorMessage = "アルバムを削除できませんでした．"
                return
              }
            } catch ServerAPI.AccessError.stepUp {
              stepUp = true
              return
            } catch ServerAPI.AccessError.sessionExpired {
              await serverManager.fetchAlbums(serverAddress: address)
              return
            } catch {
              serverManager.errorMessage = "接続を確認してから再試行してください．"
              return
            }
            await serverManager.fetchAlbums(serverAddress: address)
        }
    }

    private func shutdownServer(serverAddress: String) {
        guard let url = URL(string: "\(serverAddress)/server/shutdown") else { return }
        let req = ServerAuth.request(url, address: serverAddress, method: "POST")
        Task {
            _ = try? await URLSession.shared.data(for: req)
            await MainActor.run {
                serverBrowser.startBrowsing()
            }
        }
    }
}

// MARK: - レーダー風パルスアニメーション

extension RemoteAlbumInfo {
  var libraryTitle: String {
    switch name {
    case "ALL VIDEOS": return "すべての動画"
    case "ALL PHOTOS": return "すべての写真"
    default: return name
    }
  }
}

private struct MediaSearchResults: View {
  let address: String
  let query: String
  let hasAlbums: Bool
  @EnvironmentObject private var manager: ServerConnectionViewModel
  @StateObject private var mediaSearch = RemoteVideoListViewModel()

  var body: some View {
    let results = mediaSearch.videos.filter { $0.filename.localizedCaseInsensitiveContains(query) }
    LazyVStack(alignment: .leading) {
      if mediaSearch.isLoading {
        ProgressView()
      } else if let error = mediaSearch.errorMessage {
        ArkErrorBanner(message: error, actionTitle: "再試行") { Task { await load() } }
      } else if results.isEmpty && !hasAlbums {
        ContentUnavailableView.search(text: query)
      }
      ForEach(results) { video in
        if let album = manager.albums.first(where: { $0.name == (video.isPhoto ? "ALL PHOTOS" : "ALL VIDEOS") }) {
          NavigationLink {
            RemoteVideoListView(serverName: album.name, serverAddress: address, albumID: album.id,
                                allServerAlbums: manager.albums, initialVideoToPlay: video)
          } label: {
            HStack {
              RemoteVideoThumbnailView(thumbnailURL: ServerAuth.mediaURL(address: address, path: "/thumbnail/\(video.id)"),
                                       duration: video.duration, forceSquare: false).frame(width: 96, height: 60)
              Text(video.filename).font(.subheadline).lineLimit(2)
              Spacer()
              Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }.contentShape(Rectangle())
          }.buttonStyle(.plain)
        }
      }
    }
    .task { await load() }
    .onChange(of: mediaSearch.sessionExpired) { _, expired in
      if expired { Task { await manager.fetchAlbums(serverAddress: address) } }
    }
  }

  private func load() async {
    await mediaSearch.fetchVideos(serverAddress: address, albumID: "SEARCH", allServerAlbums: manager.albums)
  }
}
