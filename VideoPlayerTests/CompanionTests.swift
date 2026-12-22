import Foundation
import Testing
@testable import VideoPlayer

/// 手元の端末との連携（HR0101/ArkServer#147・#152・#153）：時刻の推定・字幕の探索・音ずれの補正・通信の形。
/// 計算はブラウザ UI（ArkServer の `client.js` の companion-core）と同じ結果になることを確かめる。
@MainActor
@Suite(.serialized)
struct CompanionTests {
  // MARK: - 材料

  private func state(
    mediaTime: Double = 10,
    duration: Double = 100,
    isPlaying: Bool = true,
    rate: Double = 1,
    abLoop: ClosedRange<Double>? = nil
  ) -> CompanionState {
    CompanionState(
      isAvailable: true, videoID: "v1", mediaTime: mediaTime, duration: duration,
      isPlaying: isPlaying, rate: rate, isMuted: false,
      abLoopStart: abLoop?.lowerBound, abLoopEnd: abLoop?.upperBound,
      isSubtitleOverlayHidden: false, listenerCount: 0, serverTime: 1_700_000_000
    )
  }

  private func close(_ value: Double?, _ expected: Double) -> Bool {
    guard let value else { return false }
    return abs(value - expected) < 1e-9
  }

  private func cue(_ index: Int, _ start: Double, _ end: Double) -> CompanionCue {
    CompanionCue(
      index: index, start: start, end: end, primary: "line \(index)", secondary: nil,
      loopStart: max(0, start - 0.25), loopEnd: end + 0.25
    )
  }

  // MARK: - Mac の再生位置の推定（#147）

  @Test("再生中は往復の半分と受け取ってからの時間だけ進め，速度を掛ける")
  func macTimeAdvancesWhilePlaying() {
    #expect(close(CompanionClock.macTime(state: state(), roundTripSeconds: 0.2, sinceResponseSeconds: 0.4), 10.5))
    #expect(CompanionClock.macTime(state: state(rate: 2), roundTripSeconds: 0, sinceResponseSeconds: 0.5) == 11)
  }

  @Test("止まっていれば進めない．進める量には上限がある")
  func macTimeStopsWhenPausedAndCapsExtrapolation() {
    #expect(CompanionClock.macTime(state: state(isPlaying: false), roundTripSeconds: 1, sinceResponseSeconds: 5) == 10)
    let far = CompanionClock.macTime(state: state(), roundTripSeconds: 0, sinceResponseSeconds: 60)
    #expect(far == 10 + CompanionClock.maxExtrapolationSeconds)
  }

  @Test("A-B ループの終わりと動画の長さを越えない．負の時間は 0 とみなす")
  func macTimeIsClamped() {
    let looping = state(mediaTime: 19.8, abLoop: 15...20)
    #expect(CompanionClock.macTime(state: looping, roundTripSeconds: 0, sinceResponseSeconds: 1) == 20)
    let nearEnd = state(mediaTime: 99.5)
    #expect(CompanionClock.macTime(state: nearEnd, roundTripSeconds: 0, sinceResponseSeconds: 2) == 100)
    #expect(CompanionClock.macTime(state: state(), roundTripSeconds: -4, sinceResponseSeconds: -1) == 10)
  }

  // MARK: - 字幕の探索（#147）

  @Test("今の位置に出ている字幕を探す．重なっていれば，あとから始まったもの．間なら nil")
  func cueSearch() {
    let cues = [cue(0, 1, 3), cue(1, 4, 6), cue(2, 5, 8), cue(3, 10, 12)]
    #expect(CompanionCueSearch.index(in: cues, at: 0.5) == nil)
    #expect(CompanionCueSearch.index(in: cues, at: 1) == 0)
    #expect(CompanionCueSearch.index(in: cues, at: 3) == nil)   // 終わりちょうどは出ていない
    #expect(CompanionCueSearch.index(in: cues, at: 5.5) == 2)
    #expect(CompanionCueSearch.index(in: cues, at: 7) == 2)
    #expect(CompanionCueSearch.index(in: cues, at: 9) == nil)
    #expect(CompanionCueSearch.index(in: cues, at: 11) == 3)
    #expect(CompanionCueSearch.index(in: [], at: 1) == nil)
    #expect(CompanionCueSearch.index(in: cues, at: .nan) == nil)
  }

  @Test("長い字幕の内側にある短い字幕が終わったら，長いほうへ戻る")
  func cueSearchFallsBackToLongerCue() {
    let cues = [cue(0, 0, 20), cue(1, 5, 6)]
    #expect(CompanionCueSearch.index(in: cues, at: 5.5) == 1)
    #expect(CompanionCueSearch.index(in: cues, at: 7) == 0)
  }

  @Test("字幕をそろえる：壊れた行を捨て，ループの区間を直し，開始の昇順に並べる")
  func cuesAreSanitized() {
    let broken = CompanionCue(index: 9, start: 5, end: 4, primary: "x", secondary: nil, loopStart: 0, loopEnd: 1)
    let badLoop = CompanionCue(index: 1, start: 8, end: 9, primary: "y", secondary: "", loopStart: 9, loopEnd: 3)
    let sanitized = CompanionCueSearch.sanitized([badLoop, broken, cue(0, 1, 2)])
    #expect(sanitized.map(\.index) == [0, 1])
    #expect(sanitized[1].loopStart == 9 && sanitized[1].loopEnd > sanitized[1].loopStart)
    #expect(sanitized[1].secondary == nil)
  }

  // MARK: - A-B ループ

  @Test("A と B から区間を作る．逆なら入れ替え，短すぎれば作らず，動画の長さで切る")
  func abSelection() {
    #expect(CompanionABSelection.range(a: 10, b: 20, duration: 100) == 10...20)
    #expect(CompanionABSelection.range(a: 20, b: 10, duration: 100) == 10...20)
    #expect(CompanionABSelection.range(a: 10, b: 10.3, duration: 100) == nil)
    #expect(CompanionABSelection.range(a: 95, b: 120, duration: 100) == 95...100)
    #expect(CompanionABSelection.range(a: -3, b: 2, duration: 0) == 0...2)
    #expect(CompanionABSelection.range(a: .nan, b: 2, duration: 0) == nil)
  }

  @Test("コマンドの本文はサーバーの形．壊れた区間は作らない")
  func commandBodies() throws {
    func json(_ command: CompanionCommand) throws -> [String: Any] {
      try JSONSerialization.jsonObject(with: JSONEncoder().encode(command)) as? [String: Any] ?? [:]
    }
    let loop = try #require(CompanionCommand.setABLoop(start: 1.5, end: 3))
    let loopJSON = try json(loop)
    #expect(loopJSON["action"] as? String == "setABLoop")
    #expect(loopJSON["start"] as? Double == 1.5 && loopJSON["end"] as? Double == 3)
    #expect(loopJSON["hidden"] == nil)

    #expect(try json(.clearABLoop).keys.sorted() == ["action"])
    let hide = try json(.setSubtitleOverlayHidden(true))
    #expect(hide["action"] as? String == "setSubtitleOverlayHidden" && hide["hidden"] as? Bool == true)

    #expect(CompanionCommand.setABLoop(start: 3, end: 3) == nil)
    #expect(CompanionCommand.setABLoop(start: -1, end: 3) == nil)
    #expect(CompanionCommand.setABLoop(start: 0, end: .infinity) == nil)
  }

  // MARK: - 手元で聴く（#152）

  @Test("合わせる位置：再生中だけ届くまでの時間を足し，補正（±500 ms まで）を足して，動画の長さで切る")
  func whisperTarget() {
    let playing = state(mediaTime: 10)
    #expect(close(WhisperSync.target(state: playing, roundTripSeconds: 0.2, sinceResponseSeconds: 0.1, offsetMilliseconds: 0), 10.2))
    #expect(WhisperSync.target(state: playing, roundTripSeconds: 0, sinceResponseSeconds: 0, offsetMilliseconds: 2_000) == 10.5)
    #expect(close(WhisperSync.target(state: playing, roundTripSeconds: 0, sinceResponseSeconds: 0, offsetMilliseconds: -200), 9.8))
    let paused = state(mediaTime: 10, isPlaying: false)
    #expect(WhisperSync.target(state: paused, roundTripSeconds: 1, sinceResponseSeconds: 1, offsetMilliseconds: 0) == 10)
    let nearEnd = state(mediaTime: 99.9)
    #expect(WhisperSync.target(state: nearEnd, roundTripSeconds: 0, sinceResponseSeconds: 1, offsetMilliseconds: 0) == 100)
    #expect(WhisperSync.target(state: state(mediaTime: 0.1), roundTripSeconds: 0, sinceResponseSeconds: 0, offsetMilliseconds: -500) == 0)
  }

  @Test("大きなずれは飛び，小さなずれは速度を 0.98〜1.02 倍で寄せ，ごく小さなずれは直さない")
  func whisperPlan() {
    let far = WhisperSync.plan(target: 10, local: 9, macRate: 1, isPlaying: true)
    #expect(far == WhisperSync.Plan(pause: false, seekTo: 10, rate: 1))

    let tiny = WhisperSync.plan(target: 10, local: 9.99, macRate: 1, isPlaying: true)
    #expect(tiny == WhisperSync.Plan(pause: false, seekTo: nil, rate: 1))

    let behind = WhisperSync.plan(target: 10, local: 9.9, macRate: 1, isPlaying: true)
    #expect(behind.seekTo == nil && abs(behind.rate - 1.02) < 1e-9)   // 1 + 0.1 × 0.5 = 1.05 → 上限 1.02

    let slightlyAhead = WhisperSync.plan(target: 10, local: 10.03, macRate: 1, isPlaying: true)
    #expect(slightlyAhead.seekTo == nil && abs(slightlyAhead.rate - 0.985) < 1e-9)

    let doubled = WhisperSync.plan(target: 10, local: 9.95, macRate: 2, isPlaying: true)
    #expect(abs(doubled.rate - 2 * 1.02) < 1e-9)
  }

  @Test("Mac が止まっていれば手元も止め，大きくずれていればその位置へ飛んでおく")
  func whisperPlanWhilePaused() {
    #expect(WhisperSync.plan(target: 10, local: 5, macRate: 1, isPlaying: false) == WhisperSync.Plan(pause: true, seekTo: 10, rate: 1))
    #expect(WhisperSync.plan(target: 10, local: 9.9, macRate: 1, isPlaying: false) == WhisperSync.Plan(pause: true, seekTo: nil, rate: 1))
    // 手元の位置が分からない（読み込み前）なら飛ぶ．壊れた速度は 1 倍
    #expect(WhisperSync.plan(target: 3, local: .nan, macRate: 0, isPlaying: true) == WhisperSync.Plan(pause: false, seekTo: 3, rate: 1))
  }

  @Test("補正は ±500 ms に収める．壊れた値は 0")
  func offsetIsClamped() {
    #expect(WhisperSync.clampedOffset(120) == 120)
    #expect(WhisperSync.clampedOffset(900) == 500)
    #expect(WhisperSync.clampedOffset(-900) == -500)
    #expect(WhisperSync.clampedOffset(.nan) == 0)
  }

  @Test("端末 ID：保存してある正しい形はそのまま，だめなら英数字だけで作り直す")
  func deviceID() {
    #expect(CompanionDeviceID.resolve(saved: "ios-abc_1", randomPart: "x") == "ios-abc_1")
    let made = CompanionDeviceID.resolve(saved: "bad id!", randomPart: "12AB-34cd")
    #expect(made == "ios-12AB34cd")
    #expect(CompanionDeviceID.isValid(made))
    let long = CompanionDeviceID.resolve(saved: nil, randomPart: String(repeating: "a", count: 100))
    #expect(long.count == 64 && CompanionDeviceID.isValid(long))
    #expect(!CompanionDeviceID.isValid(""))
    #expect(!CompanionDeviceID.isValid("日本語"))
  }

  // MARK: - リアクション（#153）

  @Test("選べる絵文字だけ送る．ひとことと名前は改行を空白にし，前後の空白を除いて切る")
  func reactionRequest() {
    #expect(CompanionReactionRequest(emoji: "🙂", message: nil, author: nil) == nil)
    let request = CompanionReactionRequest(emoji: "👍", message: "  いい\nね  ", author: String(repeating: "名", count: 30))
    #expect(request?.message == "いい ね")
    #expect(request?.author.count == CompanionReactionRequest.maxAuthorLength)
    #expect(CompanionReactionRequest.allowedEmoji == ["👍", "😂", "😮", "😢", "❤️", "👏", "🔥", "❓"])
  }

  // MARK: - サーバーの JSON を読む

  @Test("状態・字幕・リアクションの JSON を読む（サーバーが省いたキーは nil）")
  func decodesServerJSON() throws {
    let stateJSON = """
      {"isAvailable":true,"videoID":"v1","mediaTime":12.5,"duration":100,"isPlaying":true,"rate":1,\
      "isMuted":true,"abLoopStart":3,"abLoopEnd":7,"isSubtitleOverlayHidden":true,"listenerCount":2,\
      "serverTime":1700000000.25}
      """
    let decoded = try JSONDecoder().decode(CompanionState.self, from: Data(stateJSON.utf8))
    #expect(decoded.mediaTime == 12.5 && decoded.abLoop == 3...7 && decoded.listenerCount == 2)

    let idleJSON = """
      {"isAvailable":false,"mediaTime":0,"duration":0,"isPlaying":false,"rate":1,"isMuted":false,\
      "isSubtitleOverlayHidden":false,"listenerCount":0,"serverTime":1}
      """
    let idle = try JSONDecoder().decode(CompanionState.self, from: Data(idleJSON.utf8))
    #expect(idle.videoID == nil && idle.abLoop == nil)

    let subtitlesJSON = """
      {"videoID":"v1","primaryName":"a.ja.srt","secondaryName":"a.en.srt","cues":[\
      {"index":0,"start":1,"end":2,"primary":"こんにちは","secondary":"Hello","loopStart":0.75,"loopEnd":2.25},\
      {"index":1,"start":3,"end":4,"primary":"さようなら","loopStart":2.75,"loopEnd":4.25}]}
      """
    let subtitles = try JSONDecoder().decode(CompanionSubtitles.self, from: Data(subtitlesJSON.utf8))
    #expect(subtitles.isBilingual && subtitles.cues.count == 2 && subtitles.cues[1].secondary == nil)
    #expect(try JSONDecoder().decode(CompanionSubtitles.self, from: Data(#"{"cues":[]}"#.utf8)) == .empty)

    let reactionsJSON = """
      [{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","videoID":"v1","author":"","timestampSeconds":42,\
      "emoji":"🔥","message":"","createdAt":1700000000}]
      """
    let notes = try JSONDecoder().decode([CompanionReactionNote].self, from: Data(reactionsJSON.utf8))
    #expect(notes.first?.emoji == "🔥" && notes.first?.timestampSeconds == 42)
  }

  // MARK: - 通信の形

  /// 宛先のパスごとに返す中身を決めておく Mac の代わり。届いた要求も記録する。
  private final class StubCompanionMac: URLProtocol {
    struct Received: Equatable {
      let method: String
      let path: String
      let query: String?
      let body: String
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var replies: [String: (Int, String)] = [:]
    nonisolated(unsafe) private static var received: [Received] = []

    static func reset(_ replies: [String: (Int, String)]) {
      lock.withLock {
        self.replies = replies
        received = []
      }
    }

    static var requests: [Received] { lock.withLock { received } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
      let url = request.url!
      let body = String(data: request.httpBody ?? Self.read(request.httpBodyStream), encoding: .utf8) ?? ""
      let (status, text) = Self.lock.withLock { () -> (Int, String) in
        Self.received.append(Received(method: request.httpMethod ?? "GET", path: url.path, query: url.query, body: body))
        return Self.replies[url.path] ?? (404, "")
      }
      let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: Data(text.utf8))
      client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func read(_ stream: InputStream?) -> Data {
      guard let stream else { return Data() }
      stream.open()
      defer { stream.close() }
      var data = Data()
      var buffer = [UInt8](repeating: 0, count: 4096)
      while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count <= 0 { break }
        data.append(buffer, count: count)
      }
      return data
    }
  }

  private let mac = "http://companion-mac.local:8080"

  private func session() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubCompanionMac.self]
    return URLSession(configuration: config)
  }

  @Test("状態・コマンド・聴く・リアクションの，メソッド・パス・中身")
  func serviceUsesTheContract() async throws {
    let stateJSON = """
      {"isAvailable":true,"videoID":"v1","mediaTime":5,"duration":60,"isPlaying":true,"rate":1,\
      "isMuted":false,"isSubtitleOverlayHidden":false,"listenerCount":1,"serverTime":1}
      """
    StubCompanionMac.reset([
      "/remote/companion/state": (200, stateJSON),
      "/remote/companion/command": (200, stateJSON),
      "/remote/companion/listen": (200, #"{"listenerCount":1,"isMuted":true}"#),
      "/remote/companion/reactions": (409, "No active player"),
    ])

    let fetched = try await CompanionService.fetchState(serverAddress: mac, listener: "ios-abc", session: session())
    #expect(fetched.mediaTime == 5)
    _ = try await CompanionService.send(.clearABLoop, serverAddress: mac, session: session())
    let listen = try await CompanionService.listen(deviceID: "ios-abc", active: true, serverAddress: mac, session: session())
    #expect(listen.isMuted)

    let reaction = try #require(CompanionReactionRequest(emoji: "👏", message: "すごい", author: "A"))
    await #expect(throws: RemoteControlServiceError.self) {
      try await CompanionService.sendReaction(reaction, serverAddress: mac, session: session())
    }

    let requests = StubCompanionMac.requests
    #expect(requests.map(\.method) == ["GET", "POST", "POST", "POST"])
    #expect(requests.map(\.path) == [
      "/remote/companion/state", "/remote/companion/command", "/remote/companion/listen", "/remote/companion/reactions",
    ])
    #expect(requests[0].query == "listener=ios-abc")
    let listenBody = try JSONSerialization.jsonObject(with: Data(requests[2].body.utf8)) as? [String: Any]
    #expect(listenBody?["deviceID"] as? String == "ios-abc" && listenBody?["active"] as? Bool == true)
    let reactionBody = try JSONSerialization.jsonObject(with: Data(requests[3].body.utf8)) as? [String: Any]
    #expect(reactionBody?["emoji"] as? String == "👏" && reactionBody?["message"] as? String == "すごい")
  }

  @Test("Macで続きを再生：開くときに startSeconds を付ける．付けなければキーごと省く")
  func openCarriesStartSeconds() throws {
    let withStart = try JSONSerialization.jsonObject(
      with: JSONEncoder().encode(RemotePlaybackOpenCommand(videoID: "v1", albumID: nil, startSeconds: 42.5))
    ) as? [String: Any]
    #expect(withStart?["startSeconds"] as? Double == 42.5)
    let without = try JSONSerialization.jsonObject(
      with: JSONEncoder().encode(RemotePlaybackOpenCommand(videoID: "v1", albumID: "a"))
    ) as? [String: Any]
    #expect(without?["startSeconds"] == nil)
  }
}
