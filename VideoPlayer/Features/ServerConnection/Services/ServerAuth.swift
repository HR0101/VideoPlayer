import Foundation
import AVFoundation

// MARK: - 認証ヘルパー
enum ServerAuth {
    // 昇格用PINは次の削除操作で一度だけ使用し，通常の認証状態は変えない．
    @MainActor private static var deletionPIN: (origin: ServerOrigin, pin: String, expiry: Date)?

    @MainActor static func authorizeDeletion(pin: String, for address: String) {
      guard let origin = ServerOrigin(address: address) else { return }
      let lifetime: TimeInterval = 60
      deletionPIN = (origin, pin, Date().addingTimeInterval(lifetime))
    }

    @MainActor static func takeDeletionPIN(for address: String) -> String? {
      defer { deletionPIN = nil }
      guard let deletionPIN, deletionPIN.expiry > Date(),
            deletionPIN.origin == ServerOrigin(address: address) else { return nil }
      return deletionPIN.pin
    }

    private static let prefix = "serverPIN_"
    private static let authCookieName = "pin"
    private static let stateLock = NSLock()
    private static var activeOrigin: ServerOrigin?

    struct ServerOrigin: Equatable {
        let scheme: String
        let host: String
        let port: Int

        init?(url: URL) {
            guard let scheme = url.scheme?.lowercased(),
                  let host = url.host?.lowercased(),
                  !host.isEmpty else {
                return nil
            }
            let defaultPort = scheme == "https" ? 443 : 80
            self.scheme = scheme
            self.host = host.hasSuffix(".") ? String(host.dropLast()) : host
            self.port = url.port ?? defaultPort
        }

        init?(address: String) {
            guard let url = URL(string: address) else { return nil }
            self.init(url: url)
        }
    }

    static func key(for address: String) -> String {
        guard let origin = ServerOrigin(address: address) else { return prefix + address }
        return prefix + "\(origin.scheme)://\(origin.host):\(origin.port)"
    }

    // MARK: PIN の保管（#9）
    //
    // PIN はキーチェーンに置く（以前の `UserDefaults` の平文の値は，最初に使うときに移して消す）。
    // 鍵は scheme・host・port をそろえた形なので，同じ Mac でもポートが違えば混ざらない。
    // - 401 を受けたら，保存してある PIN は合っていないので消す（PIN の入力をやり直す）。
    // - 「接続解除」はつなぎ直すためのものなので，PIN は残す。

    /// 実機（署名したアプリ）ではキーチェーン。キーチェーンを使えない署名なしのテスト用のアプリでは，動かしている間だけ覚える。
    private static let usesKeychain = KeychainPINStorage.isAvailable()
    private static let pinStorage: PINStorage = usesKeychain ? KeychainPINStorage() : MemoryPINStorage()
    private static var didMigrateLegacyPINs = false

    /// 以前の平文の PIN を，一度だけキーチェーンへ移す。
    private static func migrateLegacyPINsIfNeeded() {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !didMigrateLegacyPINs else { return }
        didMigrateLegacyPINs = true
        // キーチェーンを使えないときは移さない（覚えるのは動かしている間だけなので，移して消すと失われる）。
        guard usesKeychain else { return }
        LegacyPINMigration.run(defaults: .standard, storage: pinStorage)
    }

    static func pin(for address: String) -> String? {
        migrateLegacyPINsIfNeeded()
        let v = pinStorage.read(key(for: address))
        return (v?.isEmpty == false) ? v : nil
    }

    static func setPIN(_ pin: String, for address: String) {
        migrateLegacyPINsIfNeeded()
        pinStorage.write(pin, account: key(for: address))
    }

    static func clear(for address: String) {
        migrateLegacyPINsIfNeeded()
        pinStorage.delete(key(for: address))
    }

    /// JSON・API・メディア系 URLSession リクエスト用: 同一サーバー向けの場合のみ PIN ヘッダを付与
    static func request(_ url: URL, address: String, method: String = "GET") -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.httpShouldHandleCookies = false
        if isSameOrigin(url: url, address: address), let pin = pin(for: address) {
            req.setValue(pin, forHTTPHeaderField: "X-Auth-PIN")
        }
        return req
    }

    /// メディア・サムネイル用 URL を構築する（PIN クエリパラメータは付与しない）
    static func mediaURL(address: String, path: String, query: [URLQueryItem] = []) -> URL? {
        guard var comps = URLComponents(string: address + path) else { return nil }
        if !query.isEmpty { comps.queryItems = query }
        return comps.url
    }

    /// POST /login でサーバー発行の HttpOnly Cookie を取得し，ストレージへ同期する．
    /// PIN 未設定（認証無効）サーバーでは /login を呼ばず，古い認証 Cookie を消去して成功を返す．
    @MainActor
    static func establishSession(
      for address: String,
      session: URLSession = .shared,
      cookieStorage: HTTPCookieStorage = .shared,
      isCurrent: () -> Bool = { true }
    ) async -> Bool {
      guard isCurrent(), let origin = ServerOrigin(address: address),
            let url = URL(string: "\(address)/login") else { return false }
      guard let pin = pin(for: address) else {
        clearSessionCookies(cookieStorage: cookieStorage)
        setActiveOrigin(origin)
        return true
      }

      // 自動保存を止め，接続先と応答を確認してから Cookie を登録する．
      var login = request(url, address: address, method: "POST")
      login.cachePolicy = .reloadIgnoringLocalCacheData
      let response = try? await session.data(for: login).1 as? HTTPURLResponse
      guard isCurrent(), !Task.isCancelled, pin == self.pin(for: address) else { return false }
      clearSessionCookies(cookieStorage: cookieStorage)
      setActiveOrigin(nil)
      guard let response, response.statusCode == 200,
            let finalURL = response.url, ServerOrigin(url: finalURL) == origin, finalURL.path == url.path,
            let header = response.value(forHTTPHeaderField: "Set-Cookie"),
            let cookie = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": header], for: url)
              .first(where: { $0.name == authCookieName }),
            cookie.isHTTPOnly, cookie.path == "/", cookie.domain.lowercased() == origin.host,
            cookie.value.removingPercentEncoding == pin else { return false }

      cookieStorage.setCookie(cookie)
      guard cookieStorage.cookies(for: url)?.contains(where: { $0.name == cookie.name && $0.value == cookie.value }) == true else { return false }
      setActiveOrigin(origin)
      return true
    }

    /// 保存されている認証用 Cookie（pin）をすべて削除する
    static func clearSessionCookies(cookieStorage: HTTPCookieStorage = .shared) {
        guard let cookies = cookieStorage.cookies else { return }
        for cookie in cookies where cookie.name == authCookieName {
            cookieStorage.deleteCookie(cookie)
        }
    }

    /// 認証セッションと HTTP キャッシュを破棄する（PIN 変更・401 検知・サーバー切替/切断時）
    static func invalidateSession(
        cookieStorage: HTTPCookieStorage = .shared,
        urlCache: URLCache = .shared
    ) {
        clearSessionCookies(cookieStorage: cookieStorage)
        setActiveOrigin(nil)
        urlCache.removeAllCachedResponses()
    }

    /// 対象 URL が接続先サーバーの origin と一致する場合のみ認証 Cookie を返す
    static func authCookies(
        for url: URL,
        address: String,
        cookieStorage: HTTPCookieStorage = .shared
    ) -> [HTTPCookie] {
        guard let urlOrigin = ServerOrigin(url: url),
              let addressOrigin = ServerOrigin(address: address),
              urlOrigin == addressOrigin else {
            return []
        }
        if currentActiveOrigin() != urlOrigin {
            return []
        }
        let stored = (cookieStorage.cookies(for: url) ?? []).filter { $0.name == authCookieName }
        return stored
    }

    /// AVURLAssetHTTPCookiesKey（Apple 公開 API）を用いて認証付き AVURLAsset を生成する
    static func mediaAsset(
        url: URL,
        address: String?,
        cookieStorage: HTTPCookieStorage = .shared
    ) -> AVURLAsset {
        guard let address, !url.isFileURL else { return AVURLAsset(url: url) }
        let cookies = authCookies(for: url, address: address, cookieStorage: cookieStorage)
        guard !cookies.isEmpty else {
            return AVURLAsset(url: url)
        }
        return AVURLAsset(url: url, options: [AVURLAssetHTTPCookiesKey: cookies])
    }

    static func mediaPlayerItem(
        url: URL,
        address: String,
        cookieStorage: HTTPCookieStorage = .shared
    ) -> AVPlayerItem {
        AVPlayerItem(asset: mediaAsset(url: url, address: address, cookieStorage: cookieStorage))
    }

    static func mediaPlayer(
        url: URL,
        address: String,
        cookieStorage: HTTPCookieStorage = .shared
    ) -> AVPlayer {
        AVPlayer(playerItem: mediaPlayerItem(url: url, address: address, cookieStorage: cookieStorage))
    }

    /// 同時再生・スライドショーの起動直前に呼ぶ。対象動画の先頭へ小さな Range リクエストを投げ、
    /// 外付けHDDのスピンアップ（スリープ復帰）や初回TCP接続のコストを先に済ませておく。
    /// これをやらないと、コールド状態のサーバーに複数本同時アクセスした際に
    /// 最初の数本が初回アクセスのレイテンシで再生開始に失敗する。
    static func prewarm(address: String, videoIDs: [String]) {
        for id in videoIDs {
            guard let url = mediaURL(address: address, path: "/video/\(id)") else { continue }
            Task.detached {
                var req = request(url, address: address)
                req.setValue("bytes=0-65535", forHTTPHeaderField: "Range")
                req.cachePolicy = .reloadIgnoringLocalCacheData
                req.timeoutInterval = 30
                _ = try? await URLSession.shared.data(for: req)
            }
        }
    }

    // MARK: - Private

    private static func isSameOrigin(url: URL, address: String) -> Bool {
        guard let urlOrigin = ServerOrigin(url: url),
              let addressOrigin = ServerOrigin(address: address) else {
            return false
        }
        return urlOrigin == addressOrigin
    }

    private static func currentActiveOrigin() -> ServerOrigin? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return activeOrigin
    }

    private static func setActiveOrigin(_ origin: ServerOrigin?) {
        stateLock.lock()
        defer { stateLock.unlock() }
        activeOrigin = origin
    }
}
