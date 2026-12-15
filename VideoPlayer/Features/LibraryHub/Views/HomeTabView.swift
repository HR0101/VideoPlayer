import SwiftUI

struct HomeTabView: View {
  @EnvironmentObject var serverManager: ServerConnectionViewModel

  @EnvironmentObject private var nav: AppNavigationState
  @State private var showPIN = false

  var body: some View {
    if let server = serverManager.server, let address = server.address {
      NavigationStack {
        if serverManager.authRequired {
          ArkEmptyStateView(icon: "lock", title: "認証が必要です", message: "Mac に表示された PIN で接続してください", actionTitle: "PINを入力", actionIcon: "key") { showPIN = true }
            .padding().navigationTitle("ホーム")
            .sheet(isPresented: $showPIN) { PINAuthSheet(stepUp: false) }
        } else if let error = serverManager.errorMessage {
          ArkEmptyStateView(icon: "wifi.exclamationmark", title: "接続エラー", message: error, actionTitle: "再試行", actionIcon: "arrow.clockwise") {
            Task { await serverManager.fetchAlbums(serverAddress: address) }
          }.padding().navigationTitle("ホーム")
        } else if serverManager.albums.isEmpty && serverManager.isLoading {
          ProgressView().navigationTitle("ホーム")
        } else {
          RemoteVideoListView(
          serverName: "ホーム",
          serverAddress: address,
          albumID: "HOME",
          allServerAlbums: serverManager.albums
        ).id(address + serverManager.albums.map(\.id).joined())
        }
      }
    } else {
      ServerConnectingView(title: "ホーム")
    }
  }
}
