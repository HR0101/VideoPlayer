import SwiftUI

struct MainTabView: View {
  @EnvironmentObject var serverManager: ServerConnectionViewModel
  @EnvironmentObject var serverBrowser: ServerBrowser
  @EnvironmentObject var navState: AppNavigationState
  @EnvironmentObject var remote: RemoteControlViewModel
  @Environment(\.scenePhase) private var phase

  private var remoteAddress: String? {
    guard phase == .active, !serverManager.authRequired, !serverManager.albums.isEmpty else { return nil }
    return serverManager.currentAddress
  }

  var body: some View {
    TabView(selection: $navState.selectedTab) {
      Tab("ホーム", systemImage: "house.fill", value: AppTab.home) { HomeTabView().remoteBar() }
      Tab("ファイル", systemImage: "folder.fill", value: AppTab.album) { AlbumListView().remoteBar() }
      Tab("オフライン", systemImage: "arrow.down.circle.fill", value: AppTab.offline) { OfflineTabContainer().remoteBar() }
      Tab("設定", systemImage: "gearshape.fill", value: AppTab.settings) { SettingsView(isEmbeddedInTab: true).remoteBar() }
    }
    .fullScreenCover(isPresented: $navState.isShowingShorts) { ShortsTabView() }
    .sheet(isPresented: $navState.isShowingRemote) { RemoteControlView().presentationDragIndicator(.visible) }
    .onAppear { serverBrowser.startBrowsing() }
    .onChange(of: serverBrowser.discoveredServers) { _, servers in
      guard !serverBrowser.manualSelection else { return }
      serverManager.updateServer(servers.first { $0.address != nil })
    }
    .onChange(of: remoteAddress, initial: true) { _, address in remote.start(serverAddress: address) }
  }
}

private extension View {
  func remoteBar() -> some View {
    safeAreaInset(edge: .bottom, spacing: 0) { RemoteMiniBar() }
  }
}

private struct RemoteMiniBar: View {
  @EnvironmentObject var nav: AppNavigationState
  @EnvironmentObject var remote: RemoteControlViewModel
  @EnvironmentObject var server: ServerConnectionViewModel

  var body: some View {
    if !nav.isShowingShorts, server.currentAddress != nil, remote.errorMessage == nil,
       remote.playbackState.isAvailable || remote.variantState.isAvailable {
      Button { nav.isShowingRemote = true } label: {
        HStack(spacing: 12) {
          Image(systemName: "desktopcomputer").foregroundStyle(.tint)
          VStack(alignment: .leading) {
            Text("Macリモコン").font(.caption).foregroundStyle(.secondary)
            Text(remote.variantState.isAvailable ? "差分再生" : remote.playbackState.title ?? "再生中")
              .font(.subheadline.weight(.semibold)).lineLimit(1)
          }
          Spacer()
          Image(systemName: "chevron.up").font(.caption.bold())
        }
        .padding(.horizontal).padding(.vertical, 10).minimumTapTarget()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: ArkTheme.radiusL))
        .shadow(color: .black.opacity(0.1), radius: 6, y: 2)
      }
      .buttonStyle(.plain).padding(.horizontal).padding(.vertical, 6)
    }
  }
}

struct OfflineTabContainer: View {
  @StateObject private var library = LocalLibraryViewModel()

  var body: some View {
    NavigationStack {
      VideoGridView(albumType: .all, albumName: "オフライン", videoManager: library)
        .toolbar {
          ToolbarItem(placement: .topBarLeading) {
            NavigationLink { AlbumListView(localOnly: true) } label: {
              Label("端末のアルバム", systemImage: "folder")
            }
          }
          ToolbarItem(placement: .topBarTrailing) {
            NavigationLink { OfflineAlbumListView() } label: {
              Label("保存したアルバム", systemImage: "arrow.down.circle")
            }
          }
        }
    }
  }
}
