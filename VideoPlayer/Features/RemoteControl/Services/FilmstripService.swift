import Foundation

enum FilmstripServiceError: LocalizedError, Equatable {
  /// 404．Mac の Ark Server が古くてフィルムストリップを配っていないか，この動画では作れない（写真・ファイルが無いなど）。
  case unavailable
  case authenticationRequired
  /// 503 が続いた（Mac がサムネイル作りで混んでいる）。
  case busy
  case invalidResponse
  case serverRejected(statusCode: Int)

  var errorDescription: String? {
    switch self {
    case .unavailable:
      return "この Mac ではフィルムストリップを使えません．Mac の Ark Server を新しくするか，動画のファイルがあるか確かめてください．"
    case .authenticationRequired:
      return "MacサーバーのPIN認証が必要です．アルバムタブでPINを入力してください．"
    case .busy:
      return "Macが混み合っています．少し待ってからもう一度お試しください．"
    case .invalidResponse:
      return "Macサーバーから正しい応答を受信できませんでした．"
    case .serverRejected(let statusCode):
      return "Macサーバーがフィルムストリップを返せませんでした（\(statusCode)）．"
    }
  }
}

/// フィルムストリップの目録とシート画像を Mac から取ってくる（HR0101/ArkServer#146）。
/// どちらも PIN をヘッダで送る（`?pin=` は使えない）。テストでは `session` を差し替える。
enum FilmstripService {
  private static let requestTimeout: TimeInterval = 15
  /// 503 のときに取り直す回数（初回を含めない）。
  static let maximumBusyRetries = 5

  static func fetchManifest(
    videoID: String,
    serverAddress: String,
    session: URLSession = .shared
  ) async throws -> FilmstripManifest {
    let request = try makeRequest(serverAddress: serverAddress, path: "/video/\(videoID)/scrubber")
    let (data, _) = try await execute(request, session: session, acceptsNotModified: false)
    guard let manifest = try? JSONDecoder().decode(FilmstripManifest.self, from: data), manifest.isUsable else {
      throw FilmstripServiceError.invalidResponse
    }
    return manifest
  }

  /// シート画像の JPEG を返す。手元に目録と同じ ETag の画像があれば，通信せずにそれを返す。
  /// 古い版しか無ければ `If-None-Match` を付けて確かめ，304 なら手元のものを使う。
  static func fetchSheet(
    _ sheet: FilmstripManifest.Sheet,
    serverAddress: String,
    cache: FilmstripSheetCache = .shared,
    session: URLSession = .shared,
    sleep: @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
  ) async throws -> Data {
    let key = serverAddress + sheet.url
    let cached = await cache.entry(for: key)
    if let cached, cached.etag == sheet.etag {
      return cached.data
    }

    var request = try makeRequest(serverAddress: serverAddress, path: sheet.url)
    if let cached {
      request.setValue(cached.etag, forHTTPHeaderField: "If-None-Match")
    }

    var retries = 0
    while true {
      do {
        let (data, response) = try await execute(request, session: session, acceptsNotModified: cached != nil)
        if response.statusCode == 304, let cached {
          let etag = response.value(forHTTPHeaderField: "ETag") ?? cached.etag
          await cache.store(cached.data, etag: etag, for: key)
          return cached.data
        }
        guard !data.isEmpty else { throw FilmstripServiceError.invalidResponse }
        let etag = response.value(forHTTPHeaderField: "ETag") ?? sheet.etag
        await cache.store(data, etag: etag, for: key)
        return data
      } catch BusyError.retryAfter(let seconds) {
        guard retries < maximumBusyRetries else { throw FilmstripServiceError.busy }
        retries += 1
        try await sleep(seconds)
      }
    }
  }

  /// `Retry-After` を秒として読む（日付の形や読めない値は 1 秒。長すぎる値は 5 秒で止める）。
  static func retryDelay(fromRetryAfter value: String?) -> TimeInterval {
    guard let value, let seconds = Double(value.trimmingCharacters(in: .whitespaces)),
          seconds.isFinite, seconds >= 0 else { return 1 }
    return min(max(seconds, 0.2), 5)
  }

  // MARK: -

  private enum BusyError: Error {
    case retryAfter(TimeInterval)
  }

  private static func makeRequest(serverAddress: String, path: String) throws -> URLRequest {
    guard let url = URL(string: serverAddress + path) else {
      throw FilmstripServiceError.invalidResponse
    }
    var request = ServerAuth.request(url, address: serverAddress)
    request.timeoutInterval = requestTimeout
    // 版の確かめは自前の ETag で行うので，URLCache の古い応答を黙って使わせない。
    request.cachePolicy = .reloadIgnoringLocalCacheData
    return request
  }

  private static func execute(
    _ request: URLRequest,
    session: URLSession,
    acceptsNotModified: Bool
  ) async throws -> (Data, HTTPURLResponse) {
    let (data, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else {
      throw FilmstripServiceError.invalidResponse
    }
    switch http.statusCode {
    case 200..<300:
      return (data, http)
    case 304 where acceptsNotModified:
      return (data, http)
    case 401:
      throw FilmstripServiceError.authenticationRequired
    case 404:
      throw FilmstripServiceError.unavailable
    case 503:
      throw BusyError.retryAfter(retryDelay(fromRetryAfter: http.value(forHTTPHeaderField: "Retry-After")))
    default:
      throw FilmstripServiceError.serverRejected(statusCode: http.statusCode)
    }
  }
}

/// シート画像の手元の置き場（アプリが動いている間だけ）。同じ動画を開き直したときに取り直さない。
/// 古いものから捨て，`capacity` 枚までにする。
actor FilmstripSheetCache {
  struct Entry: Sendable {
    let data: Data
    let etag: String
  }

  static let shared = FilmstripSheetCache()

  private let capacity: Int
  private var entries: [String: Entry] = [:]
  private var order: [String] = []

  init(capacity: Int = 48) {
    self.capacity = max(1, capacity)
  }

  func entry(for key: String) -> Entry? {
    guard let entry = entries[key] else { return nil }
    touch(key)
    return entry
  }

  func store(_ data: Data, etag: String, for key: String) {
    entries[key] = Entry(data: data, etag: etag)
    touch(key)
    while order.count > capacity {
      let oldest = order.removeFirst()
      entries[oldest] = nil
    }
  }

  private func touch(_ key: String) {
    order.removeAll { $0 == key }
    order.append(key)
  }
}
