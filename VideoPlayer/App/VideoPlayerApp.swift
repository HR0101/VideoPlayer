import SwiftUI
import UIKit
import AVFoundation

@main
struct VideoPlayerApp: App {
    @StateObject private var appSettings = AppSettings()
    @StateObject private var serverBrowser = ServerBrowser()
    @StateObject private var serverManager = ServerConnectionViewModel()
    /// アップロード・ダウンロード（アプリを閉じても続く）。OS に裏で起こされたときにも，ここで作られる。
    @StateObject private var downloadManager = TransferCenter.shared
    @StateObject private var navState = AppNavigationState()
    @StateObject private var remoteControlViewModel = RemoteControlViewModel()
    /// 端末に保存したサーバーのアルバム（#132）。
    @StateObject private var offlineStore = OfflineAlbumStore()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // 動画アプリとして、端末のサイレント（消音）スイッチに関係なく音声を再生する。
        // これを設定しないと既定が .soloAmbient になり、消音モード時にアプリ全体で音が出なくなる。
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            print("AVAudioSession の設定に失敗: \(error)")
        }

        // サムネイルを AsyncImage（共有URLSession）で大量に読むため、既定では小さい
        // URLCache を拡大する。サーバー側の Cache-Control と合わせて再取得を防ぐ。
        URLCache.shared = URLCache(
            memoryCapacity: 64 * 1024 * 1024,
            diskCapacity: 512 * 1024 * 1024
        )
    }

    var body: some Scene {
        WindowGroup {
            ZStack(alignment: .bottom) {
                MainTabView()
                    .environmentObject(appSettings)
                    .environmentObject(serverBrowser)
                    .environmentObject(serverManager)
                    .environmentObject(downloadManager)
                    .environmentObject(navState)
                    .environmentObject(remoteControlViewModel)
                    .environmentObject(offlineStore)
                    // サーバーにつないだら，そのサーバーから保存したアルバムの増減を合わせる（#132）。
                    .onChange(of: serverManager.currentAddress, initial: true) { _, address in
                        if let address { offlineStore.syncAll(serverAddress: address) }
                    }
                    // Mac の画面の QR を読み取ると開く。PIN を打たずにその Mac へつなぐ。
                    .onOpenURL { url in
                        guard let link = PairingLink(url: url) else { return }
                        navState.selectedTab = .home
                        Task { await serverManager.pair(link, browser: serverBrowser) }
                    }
                    .alert(
                        "QRコードでつなげませんでした",
                        isPresented: Binding(
                            get: { serverManager.pairingMessage != nil },
                            set: { if !$0 { serverManager.pairingMessage = nil } }
                        )
                    ) {
                        Button("OK", role: .cancel) {}
                    } message: {
                        Text(serverManager.pairingMessage ?? "")
                    }
                    // オフライン中に変えた視聴位置やお気に入りが残っていれば，アプリに戻ったときに送る（#132）。
                    .onChange(of: scenePhase) { _, phase in
                        if phase == .active { Task { await PlaybackSyncService.shared.sendPending() } }
                    }

                // 送り受けの進み具合。画面をふさがず，下に小さく出す。
                TransferPanel(center: downloadManager)
                    .padding(.bottom, 64)
                    .zIndex(100)
            }
        }
        // 送り受けが終わると，OS がアプリを裏で起こす。届いた結果を受け取り終えるまで待つ。
        .backgroundTask(.urlSession(BackgroundTransferEngine.sessionIdentifier)) {
            await TransferCenter.shared.handleBackgroundEvents()
        }
    }
}
