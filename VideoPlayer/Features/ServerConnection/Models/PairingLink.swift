import Foundation

/// Mac の画面の QR コードに入っている，このアプリを開くリンク。
///
/// `arkplayer://pair?url=http://192.168.1.2:8080&name=<Bonjour の名前>&t=<使い捨ての合言葉>`
/// - `url`: 接続先。同じ Wi-Fi の中（プライベートな IP・`.local`）だけを受け付ける。
/// - `name`: Mac が Bonjour で公開している名前。見つけたサーバーと突き合わせて，そのサーバーにつなぐ。
/// - `t`: PIN 認証がオンのときだけ付く。`POST /pair` に送ると PIN が返る（1 回だけ・数分で切れる）。
struct PairingLink: Equatable, Sendable {
  static let scheme = "arkplayer"

  /// 接続先（`http://host:port`。末尾の `/` は付けない）
  let serverAddress: String
  let serviceName: String?
  let token: String?

  init?(url: URL) {
    guard url.scheme?.lowercased() == Self.scheme, url.host?.lowercased() == "pair",
          let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
    func value(_ name: String) -> String? {
      guard let raw = items.first(where: { $0.name == name })?.value?.trimmingCharacters(in: .whitespaces),
            !raw.isEmpty else { return nil }
      return raw
    }
    guard let raw = value("url"), let server = URLComponents(string: raw),
          let scheme = server.scheme?.lowercased(), scheme == "http" || scheme == "https",
          let host = server.host, Self.isLocalNetworkHost(host),
          server.user == nil, server.password == nil else { return nil }
    let port = server.port.map { ":\($0)" } ?? ""
    serverAddress = "\(scheme)://\(host)\(port)"
    serviceName = value("name")
    token = value("t")
  }

  /// 同じ Wi-Fi の中の宛先か（ほかの場所のサーバーへ合言葉を送らないため）。
  static func isLocalNetworkHost(_ host: String) -> Bool {
    let lower = host.lowercased()
    if lower == "localhost" || lower.hasSuffix(".local") || lower.hasSuffix(".local.") { return true }
    let parts = lower.split(separator: ".").compactMap { Int($0) }
    guard parts.count == 4, lower.split(separator: ".").count == 4, parts.allSatisfy({ (0...255).contains($0) }) else {
      return false
    }
    switch (parts[0], parts[1]) {
    case (10, _), (127, _), (192, 168), (169, 254): return true
    case (172, 16...31): return true
    default: return false
    }
  }
}

/// QR の合言葉を Mac に送り，PIN を受け取る。
enum PairingClient {
  enum Failure: Error, Equatable {
    /// 合言葉が使えない（使用済み・時間切れ・PIN の変更など）
    case rejected
    /// Mac につながらない
    case unreachable
  }

  static func exchange(address: String, token: String, session: URLSession = .shared) async throws -> String {
    guard let url = URL(string: "\(address)/pair") else { throw Failure.unreachable }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.httpShouldHandleCookies = false
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.setValue(token, forHTTPHeaderField: "X-Pair-Token")
    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await session.data(for: request)
    } catch {
      throw Failure.unreachable
    }
    guard let status = (response as? HTTPURLResponse)?.statusCode else { throw Failure.unreachable }
    guard status == 200 else { throw status == 401 ? Failure.rejected : Failure.unreachable }
    struct Reply: Decodable { let pin: String }
    guard let pin = try? JSONDecoder().decode(Reply.self, from: data).pin, !pin.isEmpty else {
      throw Failure.rejected
    }
    return pin
  }
}
