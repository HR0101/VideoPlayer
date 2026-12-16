import Foundation
import Testing
@testable import VideoPlayer

/// Mac の画面の QR から，PIN を打たずにつなぐ。
@MainActor
@Suite(.serialized)
struct QRPairingTests {
  /// `POST /pair` の代わり。
  private final class StubPair: URLProtocol {
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var body = #"{"pin":"654321"}"#
    nonisolated(unsafe) static var fails = false
    nonisolated(unsafe) static var receivedTokens: [String] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
      if Self.fails {
        client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
        return
      }
      Self.receivedTokens.append(request.value(forHTTPHeaderField: "X-Pair-Token") ?? "")
      let response = HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: "HTTP/1.1", headerFields: nil)!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: Data(Self.body.utf8))
      client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
  }

  private func session(status: Int = 200, body: String = #"{"pin":"654321"}"#, fails: Bool = false) -> URLSession {
    StubPair.status = status
    StubPair.body = body
    StubPair.fails = fails
    StubPair.receivedTokens = []
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubPair.self]
    return URLSession(configuration: config)
  }

  private func link(_ string: String) -> PairingLink? {
    PairingLink(url: URL(string: string)!)
  }

  @Test("QR のリンクから，接続先・Mac の名前・合言葉を読む")
  func parsesLink() throws {
    let parsed = try #require(link("arkplayer://pair?url=http://192.168.1.2:8080/&name=%E6%9B%B8%E6%96%8E&t=abc"))
    #expect(parsed.serverAddress == "http://192.168.1.2:8080")
    #expect(parsed.serviceName == "書斎")
    #expect(parsed.token == "abc")

    let noAuth = try #require(link("arkplayer://pair?url=http://mymac.local:8080"))
    #expect(noAuth.token == nil, "PIN 認証がオフなら合言葉は無い")
  }

  @Test("同じ Wi-Fi の外の宛先や，形の違うリンクは受け付けない")
  func rejectsOutsideOrMalformedLinks() {
    #expect(link("arkplayer://pair?url=http://example.com:8080&t=abc") == nil, "インターネットの宛先には合言葉を送らない")
    #expect(link("arkplayer://pair?url=http://8.8.8.8:8080&t=abc") == nil)
    #expect(link("arkplayer://pair?url=ftp://192.168.1.2&t=abc") == nil)
    #expect(link("arkplayer://pair?url=http://user:pw@192.168.1.2:8080") == nil)
    #expect(link("arkplayer://other?url=http://192.168.1.2:8080") == nil)
    #expect(link("https://pair?url=http://192.168.1.2:8080") == nil)
    #expect(link("arkplayer://pair?t=abc") == nil, "接続先が無い")
    #expect(PairingLink.isLocalNetworkHost("172.20.0.5"))
    #expect(!PairingLink.isLocalNetworkHost("172.32.0.5"))
    #expect(PairingLink.isLocalNetworkHost("10.0.0.8"))
  }

  @Test("合言葉を送ると PIN が返る。使えない合言葉と，つながらないときは分けて知らせる")
  func exchangesTokenForPIN() async throws {
    let pin = try await PairingClient.exchange(address: "http://192.168.1.2:8080", token: "abc", session: session())
    #expect(pin == "654321")
    #expect(StubPair.receivedTokens == ["abc"], "合言葉はヘッダーで送る")

    await #expect(throws: PairingClient.Failure.rejected) {
      try await PairingClient.exchange(address: "http://192.168.1.2:8080", token: "old", session: session(status: 401, body: "{}"))
    }
    await #expect(throws: PairingClient.Failure.unreachable) {
      try await PairingClient.exchange(address: "http://192.168.1.2:8080", token: "abc", session: session(fails: true))
    }
  }

  @Test("QR でつなぐと PIN を保存し，まだ見つかっていない Mac はあとでつなぐ先にする")
  func pairingStoresPINAndPrefersTheMac() async throws {
    let address = "http://192.168.77.2:8080"
    defer { ServerAuth.clear(for: address) }
    let manager = ServerConnectionViewModel()
    let browser = ServerBrowser()
    browser.manualSelection = true
    let parsed = try #require(link("arkplayer://pair?url=\(address)&name=Studio&t=abc"))

    await manager.pair(parsed, browser: browser, session: session())

    #expect(ServerAuth.pin(for: address) == "654321")
    #expect(browser.preferredName == "Studio")
    #expect(!browser.manualSelection, "QR を読んだら，自動でつなぐ")
    #expect(manager.pairingMessage == nil)
  }

  @Test("使えない QR なら，PIN を保存せずに理由を出す")
  func rejectedPairingShowsMessage() async throws {
    let address = "http://192.168.77.3:8080"
    defer { ServerAuth.clear(for: address) }
    let manager = ServerConnectionViewModel()
    let parsed = try #require(link("arkplayer://pair?url=\(address)&name=Studio&t=old"))

    await manager.pair(parsed, browser: ServerBrowser(), session: session(status: 401, body: "{}"))

    #expect(ServerAuth.pin(for: address) == nil)
    #expect(manager.pairingMessage?.contains("もう一度読み取って") == true)
  }
}
