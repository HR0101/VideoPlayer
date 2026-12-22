import Foundation

/// 手元の端末との連携（`/remote/companion/...`）の通信（HR0101/ArkServer#147・#152・#153）。
/// PIN は `ServerAuth` で付け，失敗は Mac リモコンと同じ `RemoteControlServiceError` で返す。
/// テストでは `session` を差し替え，実際のネットワークなしで確かめる。
enum CompanionService {
  private static let requestTimeout: TimeInterval = 8

  /// 連携用の再生状態。「手元で聴く」中は `listener` に端末 ID を付ける（サーバーは便りとして数える）。
  static func fetchState(
    serverAddress: String,
    listener: String? = nil,
    session: URLSession = .shared
  ) async throws -> CompanionState {
    var query: [URLQueryItem] = []
    if let listener { query.append(URLQueryItem(name: "listener", value: listener)) }
    let request = try makeRequest(serverAddress: serverAddress, path: "/remote/companion/state", method: "GET", query: query)
    return try decode(CompanionState.self, from: try await execute(request, session: session))
  }

  /// A-B ループと Mac 側の字幕の表示を切り替える。成功すれば新しい状態が返る。
  static func send(
    _ command: CompanionCommand,
    serverAddress: String,
    session: URLSession = .shared
  ) async throws -> CompanionState {
    var request = try makeRequest(serverAddress: serverAddress, path: "/remote/companion/command", method: "POST")
    request.httpBody = try JSONEncoder().encode(command)
    return try decode(CompanionState.self, from: try await execute(request, session: session))
  }

  /// Mac で表示中の外部字幕（対訳つき）。
  static func fetchSubtitles(serverAddress: String, session: URLSession = .shared) async throws -> CompanionSubtitles {
    let request = try makeRequest(serverAddress: serverAddress, path: "/remote/companion/subtitles", method: "GET")
    return try decode(CompanionSubtitles.self, from: try await execute(request, session: session))
  }

  /// 「手元で聴く」を始める（`active` が true）・やめる。
  @discardableResult
  static func listen(
    deviceID: String,
    active: Bool,
    serverAddress: String,
    session: URLSession = .shared
  ) async throws -> CompanionListenResponse {
    let request = try listenRequest(deviceID: deviceID, active: active, serverAddress: serverAddress)
    return try decode(CompanionListenResponse.self, from: try await execute(request, session: session))
  }

  /// `POST /remote/companion/listen` の要求。アプリを終えるときは，応答を待たずにこれをそのまま投げる。
  static func listenRequest(deviceID: String, active: Bool, serverAddress: String) throws -> URLRequest {
    var request = try makeRequest(serverAddress: serverAddress, path: "/remote/companion/listen", method: "POST")
    request.httpBody = try JSONEncoder().encode(CompanionListenRequest(deviceID: deviceID, active: active))
    return request
  }

  /// 再生中の動画に届いたリアクション（再生位置の順）。
  static func fetchReactions(serverAddress: String, session: URLSession = .shared) async throws -> [CompanionReactionNote] {
    let request = try makeRequest(serverAddress: serverAddress, path: "/remote/companion/reactions", method: "GET")
    return try decode([CompanionReactionNote].self, from: try await execute(request, session: session))
  }

  /// リアクションを Mac の画面に送る。
  @discardableResult
  static func sendReaction(
    _ reaction: CompanionReactionRequest,
    serverAddress: String,
    session: URLSession = .shared
  ) async throws -> CompanionReactionNote {
    var request = try makeRequest(serverAddress: serverAddress, path: "/remote/companion/reactions", method: "POST")
    request.httpBody = try JSONEncoder().encode(reaction)
    return try decode(CompanionReactionNote.self, from: try await execute(request, session: session))
  }

  // MARK: - 共通

  private static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
    do {
      return try JSONDecoder().decode(type, from: data)
    } catch {
      throw RemoteControlServiceError.invalidResponse
    }
  }

  private static func makeRequest(
    serverAddress: String,
    path: String,
    method: String,
    query: [URLQueryItem] = []
  ) throws -> URLRequest {
    guard var components = URLComponents(string: serverAddress + path) else {
      throw RemoteControlServiceError.invalidServerAddress
    }
    if !query.isEmpty { components.queryItems = query }
    guard let url = components.url else { throw RemoteControlServiceError.invalidServerAddress }
    var request = ServerAuth.request(url, address: serverAddress, method: method)
    request.timeoutInterval = requestTimeout
    // 再生位置は刻々と変わるので，キャッシュを使わない
    request.cachePolicy = .reloadIgnoringLocalCacheData
    if method != "GET" {
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    return request
  }

  private static func execute(_ request: URLRequest, session: URLSession) async throws -> Data {
    let (data, response) = try await session.data(for: request)
    guard let httpResponse = response as? HTTPURLResponse else {
      throw RemoteControlServiceError.invalidResponse
    }
    if httpResponse.statusCode == 401 {
      throw RemoteControlServiceError.authenticationRequired
    }
    guard (200..<300).contains(httpResponse.statusCode) else {
      let serverMessage = String(data: data, encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines)
      let message = serverMessage.flatMap { $0.isEmpty ? nil : $0 } ?? "Macサーバーが操作を受け付けませんでした．"
      throw RemoteControlServiceError.serverRejected(statusCode: httpResponse.statusCode, message: message)
    }
    return data
  }
}
