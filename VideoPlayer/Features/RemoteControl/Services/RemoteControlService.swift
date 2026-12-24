import Foundation

enum RemoteControlServiceError: LocalizedError {
  case invalidServerAddress
  case authenticationRequired
  case invalidResponse
  case serverRejected(statusCode: Int, message: String)
  /// Mac の ArkServer が古く，差分切り替え再生のリモコンの API を持たない（404）
  case variantRemoteUnsupported

  var errorDescription: String? {
    switch self {
    case .invalidServerAddress:
      return "サーバーアドレスが正しくありません．"
    case .authenticationRequired:
      return "MacサーバーのPIN認証が必要です．アルバムタブでPINを入力してください．"
    case .invalidResponse:
      return "Macサーバーから正しい応答を受信できませんでした．"
    case .serverRejected(_, let message):
      return message
    case .variantRemoteUnsupported:
      return "MacのArkServerが，差分切り替え再生のリモコンに対応していません．ArkServerを更新してください．"
    }
  }
}

/// Mac の再生をリモコンで操作する通信。
/// テストでは `session` を差し替え，実際のネットワークなしで確かめる（#8）。
enum RemoteControlService {
  private static let requestTimeout: TimeInterval = 10

  static func fetchState(serverAddress: String, session: URLSession = .shared) async throws -> RemotePlaybackState {
    let request = try makeRequest(
      serverAddress: serverAddress,
      path: "/remote/playback",
      method: "GET"
    )
    let data = try await execute(request, session: session)
    do {
      return try JSONDecoder().decode(RemotePlaybackState.self, from: data)
    } catch {
      throw RemoteControlServiceError.invalidResponse
    }
  }

  static func send(
    _ command: RemoteControlCommand,
    serverAddress: String,
    session: URLSession = .shared
  ) async throws -> RemotePlaybackState {
    var request = try makeRequest(
      serverAddress: serverAddress,
      path: "/remote/playback/command",
      method: "POST"
    )
    request.httpBody = try JSONEncoder().encode(command)
    let data = try await execute(request, session: session)
    do {
      return try JSONDecoder().decode(RemotePlaybackState.self, from: data)
    } catch {
      throw RemoteControlServiceError.invalidResponse
    }
  }

  static func open(
    videoID: String,
    albumID: String?,
    startSeconds: Double? = nil,
    serverAddress: String,
    session: URLSession = .shared
  ) async throws {
    var request = try makeRequest(
      serverAddress: serverAddress,
      path: "/remote/playback/open",
      method: "POST"
    )
    request.httpBody = try JSONEncoder().encode(
      RemotePlaybackOpenCommand(videoID: videoID, albumID: albumID, startSeconds: startSeconds)
    )
    _ = try await execute(request, session: session)
  }

  // MARK: - 差分切り替え再生

  static func fetchVariantState(serverAddress: String, session: URLSession = .shared) async throws -> RemoteVariantState {
    let request = try makeRequest(
      serverAddress: serverAddress,
      path: "/remote/variant",
      method: "GET"
    )
    let data = try await executeVariant(request, session: session)
    do {
      return try JSONDecoder().decode(RemoteVariantState.self, from: data)
    } catch {
      throw RemoteControlServiceError.invalidResponse
    }
  }

  static func sendVariant(
    _ command: RemoteVariantControlCommand,
    serverAddress: String,
    session: URLSession = .shared
  ) async throws -> RemoteVariantState {
    var request = try makeRequest(
      serverAddress: serverAddress,
      path: "/remote/variant/command",
      method: "POST"
    )
    request.httpBody = try JSONEncoder().encode(command)
    let data = try await executeVariant(request, session: session)
    do {
      return try JSONDecoder().decode(RemoteVariantState.self, from: data)
    } catch {
      throw RemoteControlServiceError.invalidResponse
    }
  }

  /// 選んだ差分を Mac の全画面で走らせる。並びはそのまま渡す（先頭が最初に見える1本）。
  static func openVariant(
    videoIDs: [String],
    serverAddress: String,
    session: URLSession = .shared
  ) async throws {
    var request = try makeRequest(
      serverAddress: serverAddress,
      path: "/remote/variant/open",
      method: "POST"
    )
    request.httpBody = try JSONEncoder().encode(
      RemoteVariantOpenCommand(videoIDs: videoIDs)
    )
    _ = try await executeVariant(request, session: session)
  }

  /// 差分の API を呼ぶ．404 は「API を持たない古い ArkServer」として，ほかの失敗と分ける．
  private static func executeVariant(_ request: URLRequest, session: URLSession) async throws -> Data {
    do {
      return try await execute(request, session: session)
    } catch RemoteControlServiceError.serverRejected(404, _) {
      throw RemoteControlServiceError.variantRemoteUnsupported
    }
  }

  private static func makeRequest(
    serverAddress: String,
    path: String,
    method: String
  ) throws -> URLRequest {
    guard let url = URL(string: serverAddress + path) else {
      throw RemoteControlServiceError.invalidServerAddress
    }
    var request = ServerAuth.request(url, address: serverAddress, method: method)
    request.timeoutInterval = requestTimeout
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
      let message = serverMessage.flatMap { message in
        message.isEmpty ? nil : message
      } ?? "Macサーバーが操作を受け付けませんでした．"
      throw RemoteControlServiceError.serverRejected(
        statusCode: httpResponse.statusCode,
        message: message
      )
    }
    return data
  }
}
