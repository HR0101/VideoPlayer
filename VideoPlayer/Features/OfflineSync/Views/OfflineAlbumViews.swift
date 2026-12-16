import SwiftUI
import UIKit

// MARK: - 保存したアルバムの一覧（#132）

/// 端末に保存したサーバーのアルバム。サーバーにつながっていなくても見られる。
struct OfflineAlbumListView: View {
  @EnvironmentObject private var offlineStore: OfflineAlbumStore
  @EnvironmentObject private var serverManager: ServerConnectionViewModel
  @ObservedObject private var playbackSync = PlaybackSyncService.shared
  @State private var albumToRemove: OfflineAlbum?

  var body: some View {
    List {
      if offlineStore.albums.isEmpty {
        ContentUnavailableView(
          "保存したアルバムはありません",
          systemImage: "arrow.down.circle",
          description: Text("ファイルのタブで，サーバーのアルバムを長押しして「端末に保存」を選ぶと，ここで見られます．")
        )
        .listRowBackground(Color.clear)
      }
      ForEach(offlineStore.albums) { album in
        NavigationLink { OfflineAlbumDetailView(albumID: album.albumID) } label: { row(album) }
          .swipeActions {
            Button("外す", role: .destructive) { albumToRemove = album }
          }
      }
      if playbackSync.hasPendingChanges {
        Label("まだ送っていない視聴位置やお気に入りがあります．サーバーにつなぐと送ります．", systemImage: "icloud.and.arrow.up")
          .font(.footnote)
          .foregroundStyle(ArkTheme.muted)
          .listRowBackground(Color.clear)
      }
    }
    .navigationTitle("保存したアルバム")
    .refreshable {
      guard let address = serverManager.currentAddress else { return }
      offlineStore.syncAll(serverAddress: address)
      await PlaybackSyncService.shared.connect(serverAddress: address)
    }
    .confirmationDialog(
      "端末から外しますか？",
      isPresented: Binding(get: { albumToRemove != nil }, set: { if !$0 { albumToRemove = nil } }),
      presenting: albumToRemove
    ) { album in
      Button("「\(album.name)」を端末から外す", role: .destructive) { offlineStore.remove(album.albumID) }
    } message: { _ in
      Text("端末に保存したファイルだけを消します．サーバーのアルバムは消えません．")
    }
  }

  private func row(_ album: OfflineAlbum) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(album.name).font(.body.weight(.semibold))
      Text(OfflineAlbumStatusText.summary(album, phase: offlineStore.phases[album.albumID]))
        .font(.caption)
        .foregroundStyle(statusColor(offlineStore.phases[album.albumID]))
    }
    .padding(.vertical, 4)
  }

  private func statusColor(_ phase: OfflineAlbumStore.Phase?) -> Color {
    if case .failed = phase { return ArkTheme.negative }
    return ArkTheme.muted
  }
}

/// 一覧に出す状態の文。
enum OfflineAlbumStatusText {
  static func summary(_ album: OfflineAlbum, phase: OfflineAlbumStore.Phase?) -> String {
    let size = ByteCountFormatter.string(fromByteCount: album.totalBytes, countStyle: .file)
    let base = "\(album.items.count) 件・\(size)"
    switch phase {
    case let .syncing(done, total) where total > 0:
      return "\(base)・保存中 \(done)/\(total)"
    case .syncing:
      return "\(base)・確認中…"
    case let .failed(message):
      return "\(base)・\(message)"
    case nil:
      return base
    }
  }
}

// MARK: - 保存したアルバムの中身

struct OfflineAlbumDetailView: View {
  let albumID: String
  @EnvironmentObject private var offlineStore: OfflineAlbumStore
  @ObservedObject private var favorites = FavoritesManager.shared
  @State private var playing: OfflineMediaItem?

  private let columns = [GridItem(.adaptive(minimum: 110), spacing: 2)]

  var body: some View {
    let album = offlineStore.album(albumID)
    ScrollView {
      if let album {
        Text(OfflineAlbumStatusText.summary(album, phase: offlineStore.phases[albumID]))
          .font(.caption)
          .foregroundStyle(ArkTheme.muted)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 16)
        LazyVGrid(columns: columns, spacing: 2) {
          ForEach(album.items) { item in
            let isFavorite = favorites.isFavorite(item.id)
            Button { playing = item } label: {
              OfflineMediaCell(item: item, folder: offlineStore.storage.folder(for: albumID), isFavorite: isFavorite)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.filename)
            .accessibilityValue(isFavorite ? "お気に入り" : "")
            // オフラインでも付け外しでき，サーバーにつないだときに送る。
            .contextMenu {
              Button { favorites.toggle(item.id) } label: {
                Label(isFavorite ? "お気に入りから外す" : "お気に入りに追加", systemImage: isFavorite ? "heart.slash" : "heart")
              }
            }
          }
        }
      }
    }
    .navigationTitle(album?.name ?? "保存したアルバム")
    .fullScreenCover(item: $playing) { item in
      let url = offlineStore.storage.fileURL(albumID: albumID, file: item.mediaFile)
      if item.isPhoto {
        OfflinePhotoView(url: url)
      } else {
        CustomVideoPlayerContainer(videoURL: url, syncID: item.id)
          .persistentSystemOverlays(.hidden)
      }
    }
  }
}

/// 一覧の 1 マス。サムネイルは端末に保存したものを読む。
private struct OfflineMediaCell: View {
  let item: OfflineMediaItem
  let folder: URL
  let isFavorite: Bool
  @State private var image: UIImage?

  var body: some View {
    ArkTheme.control
      .aspectRatio(1, contentMode: .fit)
      .overlay {
        if let image { Image(uiImage: image).resizable().scaledToFill() }
        else { Image(systemName: item.isPhoto ? "photo" : "film").foregroundStyle(ArkTheme.muted) }
      }
      .overlay(alignment: .bottomTrailing) {
        if !item.isPhoto {
          Text(Duration.seconds(item.duration).formatted(.time(pattern: .minuteSecond)))
            .font(.caption2.monospacedDigit())
            .padding(.horizontal, 4)
            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
            .foregroundStyle(.white)
            .padding(4)
        }
      }
      .overlay(alignment: .topLeading) {
        if isFavorite {
          Image(systemName: "heart.fill")
            .font(.caption)
            .foregroundStyle(.white)
            .shadow(radius: 2)
            .padding(5)
        }
      }
      .clipped()
      .task(id: item.id) {
        guard let thumb = item.thumbnailFile else { return }
        let url = folder.appendingPathComponent(thumb)
        image = await Task.detached(priority: .utility) { UIImage(contentsOfFile: url.path) }.value
      }
  }
}

/// 保存した写真を全画面で見る。
private struct OfflinePhotoView: View {
  let url: URL
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    ZStack(alignment: .topTrailing) {
      Color.black.ignoresSafeArea()
      if let image = UIImage(contentsOfFile: url.path) {
        Image(uiImage: image).resizable().scaledToFit().ignoresSafeArea()
      } else {
        Text("写真を開けませんでした").foregroundStyle(.white)
      }
      Button { dismiss() } label: {
        Image(systemName: "xmark.circle.fill").font(.title).foregroundStyle(.white.opacity(0.85))
      }
      .padding()
      .accessibilityLabel("閉じる")
    }
  }
}
