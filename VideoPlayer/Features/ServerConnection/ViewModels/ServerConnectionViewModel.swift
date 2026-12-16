import Foundation
import MediaServerKit

// MARK: - Server Data Models
// RemoteAlbumInfo / RemoteVideoInfo は MediaServerKit に集約（Mac サーバーと共有）

@MainActor
final class ServerConnectionViewModel: ObservableObject {
    @Published var server: DiscoveredServer?
    @Published var albums: [RemoteAlbumInfo] = []
    @Published var isLoading = false
    @Published var errorMessage: String?
    @Published var authRequired = false
    /// QR からつなげなかったときに出す文（出したら nil に戻す）。
    @Published var pairingMessage: String?

    private var fetchID = UUID()
    @Published private(set) var currentAddress: String?

    func updateServer(_ newServer: DiscoveredServer?) {
        if let address = currentAddress { _ = ServerAuth.takeDeletionPIN(for: address) }
        guard let newServer = newServer, let address = newServer.address else {
            RemoteVideoListViewModel.invalidateAllMediaCache()
            self.server = nil
            self.albums = []
            self.currentAddress = nil
            fetchID = UUID()
            isLoading = false
            authRequired = false
            ServerAuth.invalidateSession()
            return
        }

        if currentAddress != address || self.server?.id != newServer.id || self.albums.isEmpty {
            if self.currentAddress != address {
                fetchID = UUID()
                albums = []
                ServerAuth.invalidateSession()
            }
            currentAddress = address
            isLoading = true
            self.server = newServer
            Task {
                guard self.server?.id == newServer.id else { return }
                await fetchAlbums(serverAddress: address)
            }
        }
    }

    /// Mac の画面の QR からつなぐ。PIN 認証がオンなら合言葉を PIN に替えて保存し，PIN を打たずにつなぐ。
    func pair(_ link: PairingLink, browser: ServerBrowser, session: URLSession = .shared) async {
        var pin: String?
        if let token = link.token {
            do {
                pin = try await PairingClient.exchange(address: link.serverAddress, token: token, session: session)
            } catch PairingClient.Failure.rejected {
                pairingMessage = "このQRコードは使えません．Macの画面に出ているQRコードを，もう一度読み取ってください．"
                return
            } catch {
                pairingMessage = "Macにつながりませんでした．iPhoneとMacが同じWi-Fiにあるか確かめてください．"
                return
            }
        }
        if let pin { ServerAuth.setPIN(pin, for: link.serverAddress) }

        // つなぐ先は Bonjour で見つけた Mac（接続先の名前が IP と違うので，PIN もそちらへ保存する）。
        browser.manualSelection = false
        browser.prefer(name: link.serviceName, pin: pin)
        guard let server = browser.discoveredServers.first(where: {
            $0.name == link.serviceName && $0.address != nil
        }), let address = server.address else {
            // まだ見つかっていなければ，見つかったときに保存してつなぐ（MainTabView の自動接続）。
            return
        }
        browser.applyPendingPIN(to: server)
        if currentAddress == address {
            // 同じ Mac にいて PIN の入力を待っていたなら，受け取った PIN でつなぎ直す。
            ServerAuth.invalidateSession()
            authRequired = false
            await fetchAlbums(serverAddress: address)
        } else {
            updateServer(server)
        }
    }

    func submitPIN(_ pin: String) {
        guard let address = currentAddress else { return }
        ServerAuth.invalidateSession()
        ServerAuth.setPIN(pin, for: address)
        authRequired = false
        Task { await fetchAlbums(serverAddress: address) }
    }

    func fetchAlbums(serverAddress: String) async {
        if currentAddress != serverAddress {
            ServerAuth.invalidateSession()
        }
        let id = UUID()
        fetchID = id
        currentAddress = serverAddress
        isLoading = true
        errorMessage = nil

        guard let url = URL(string: "\(serverAddress)/albums") else {
            errorMessage = "無効なサーバーアドレスです。"
            isLoading = false
            return
        }

        do {
            let request = ServerAuth.request(url, address: serverAddress)
            let (data, response) = try await URLSession.shared.data(for: request)
            guard fetchID == id else { return }
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            if http.statusCode == 401 {
                // 送った PIN は合っていないので消し，入力をやり直してもらう（#9）。
                // 送ったあとに新しい PIN が保存されていたら（QR でつないだ直後など），それは消さない。
                if let sent = request.value(forHTTPHeaderField: "X-Auth-PIN"), ServerAuth.pin(for: serverAddress) == sent {
                    ServerAuth.clear(for: serverAddress)
                }
                RemoteVideoListViewModel.invalidateAllMediaCache()
                self.authRequired = true
                self.albums = []
                self.isLoading = false
                // サムネイルには Cache-Control（1時間）が付いているため、認証が無効になっても
                // キャッシュ済み画像は表示され続けてしまう。認証切れを検知したこのタイミングで
                // Cookie と HTTP キャッシュを破棄し、「締め出されたのに画像だけ見える」状態を防ぐ。
                ServerAuth.invalidateSession()
                return
            }
            self.authRequired = false
            // PIN 有効サーバー向けに POST /login で HttpOnly Cookie を確立し、
            // AsyncImage / AVPlayer の認証をアルバム表示前に完了させる。
            guard http.statusCode == 200 else { throw URLError(.badServerResponse) }
            let authenticated = await ServerAuth.establishSession(for: serverAddress) {
              self.fetchID == id
            }
            guard fetchID == id else { return }
            guard authenticated else {
              albums = []
              isLoading = false
              errorMessage = "動画の認証に失敗しました．接続とPINを確認して再試行してください．"
              return
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            self.albums = try decoder.decode([RemoteAlbumInfo].self, from: data)
            Task {
                await PlaybackSyncService.shared.connect(serverAddress: serverAddress)
            }
        } catch {
            guard fetchID == id else { return }
            errorMessage = "サーバーアルバムの取得に失敗しました。"
        }
        isLoading = false
    }
}
