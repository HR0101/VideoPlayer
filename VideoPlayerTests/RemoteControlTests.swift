import Foundation
import Testing
@testable import VideoPlayer

/// iPhone のリモコン：通信・古い応答の破棄・「Macで再生」の失敗表示（#7・#8・#10）。
@MainActor
@Suite(.serialized)
struct RemoteControlTests {
  // MARK: - Mac の代わり

  /// 宛先（host + path）ごとに，返す中身と遅らせる時間を順に積んでおく。届いた要求も記録する。
  private final class StubMac: URLProtocol {
    struct Reply {
      var status = 200
      var body = ""
      var delay: TimeInterval = 0
      var fails = false
    }

    struct Received: Equatable {
      let method: String
      let host: String
      let path: String
      let body: String
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var replies: [String: [Reply]] = [:]
    nonisolated(unsafe) private static var received: [Received] = []

    static func reset() {
      lock.withLock { replies = [:]; received = [] }
    }

    static func enqueue(_ host: String, _ path: String, _ reply: Reply) {
      lock.withLock { replies["\(host)\(path)", default: []].append(reply) }
    }

    static var requests: [Received] { lock.withLock { received } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
      let url = request.url!
      let host = url.host ?? ""
      let body = String(data: request.httpBody ?? Self.read(request.httpBodyStream), encoding: .utf8) ?? ""
      let reply: Reply = Self.lock.withLock {
        Self.received.append(Received(method: request.httpMethod ?? "GET", host: host, path: url.path, body: body))
        let key = "\(host)\(url.path)"
        guard var queue = Self.replies[key], !queue.isEmpty else { return Reply(status: 404) }
        let next = queue.removeFirst()
        // 最後の 1 つは使い回す（定期の取得が何度来ても返せるように）。
        if queue.isEmpty { queue = [next] }
        Self.replies[key] = queue
        return next
      }
      // 応答を返し終えるまで，この要求の処理を持っておく（弱く持つと，先に消えて応答が返らない）。
      // URLProtocol の client へは，startLoading を呼ばれたスレッド（の run loop）から伝える決まり。
      // 別のスレッドから伝えると，まれに応答が届かず，要求が時間切れになる（CI で落ちていた）。
      let runLoop = CFRunLoopGetCurrent()
      let deliver = {
        if reply.fails {
          self.client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
          return
        }
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: nil)!
        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        self.client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        self.client?.urlProtocolDidFinishLoading(self)
      }
      guard reply.delay > 0 else {
        deliver()
        return
      }
      DispatchQueue.global().asyncAfter(deadline: .now() + reply.delay) {
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue, deliver)
        CFRunLoopWakeUp(runLoop)
      }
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

  private let macA = "http://mac-a.local:8080"
  private let macB = "http://mac-b.local:8080"

  private func session() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubMac.self]
    return URLSession(configuration: config)
  }

  /// 定期の取得は始めの 1 回だけにする（間隔をとても長くする）。
  private func makeViewModel() -> RemoteControlViewModel {
    RemoteControlViewModel(session: session(), pollingIntervalNanoseconds: 3_600_000_000_000, openRefreshDelayNanoseconds: 0)
  }

  private func playback(time: Double, title: String = "clip") -> String {
    """
    {"isAvailable":true,"videoID":"v1","title":"\(title)","currentTime":\(time),"duration":100,\
    "isPlaying":true,"volume":0.5,"isMuted":false,"canPlayPrevious":true,"canPlayNext":true}
    """
  }

  private var idleVariant: String {
    let data = try! JSONEncoder().encode(RemoteVariantState.idle)
    return String(decoding: data, as: UTF8.self)
  }

  private func stubMac(_ address: String, playbackReplies: [StubMac.Reply]) {
    let host = URL(string: address)!.host!
    for reply in playbackReplies { StubMac.enqueue(host, "/remote/playback", reply) }
    StubMac.enqueue(host, "/remote/variant", StubMac.Reply(body: idleVariant))
  }

  /// 条件がそろうまで待つ。回数ではなく時刻で区切る（CI の遅いシミュレーターでは，
  /// 10 ms の待ちを 200 回くり返しても代わりの Mac の応答が届かないことがあったため）。
  private func waitUntil(timeout: Duration = .seconds(10), _ condition: () -> Bool) async {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
  }

  // MARK: - 通信の形（#8）

  @Test("状態の取得・操作・Macで開くの，メソッド・パス・中身・JSON の読み取り")
  func serviceUsesTheContract() async throws {
    StubMac.reset()
    let host = "mac-a.local"
    StubMac.enqueue(host, "/remote/playback", StubMac.Reply(body: playback(time: 12)))
    StubMac.enqueue(host, "/remote/playback/command", StubMac.Reply(body: playback(time: 42)))
    StubMac.enqueue(host, "/remote/playback/open", StubMac.Reply(body: "{}"))

    let state = try await RemoteControlService.fetchState(serverAddress: macA, session: session())
    #expect(state.currentTime == 12 && state.isPlaying && state.title == "clip")

    let after = try await RemoteControlService.send(
      RemoteControlCommand(action: .seekTo, value: 42), serverAddress: macA, session: session()
    )
    #expect(after.currentTime == 42)

    try await RemoteControlService.open(videoID: "v9", albumID: "al", serverAddress: macA, session: session())

    let requests = StubMac.requests
    #expect(requests.map(\.method) == ["GET", "POST", "POST"])
    #expect(requests.map(\.path) == ["/remote/playback", "/remote/playback/command", "/remote/playback/open"])
    let command = try JSONDecoder().decode(RemoteControlCommand.self, from: Data(requests[1].body.utf8))
    #expect(command.action == .seekTo && command.value == 42)
    let open = try JSONDecoder().decode(RemotePlaybackOpenCommand.self, from: Data(requests[2].body.utf8))
    #expect(open.videoID == "v9" && open.albumID == "al")
  }

  @Test("401・409・読めない JSON・タイムアウトを，それぞれの理由に分ける")
  func errorsAreClassified() async {
    StubMac.reset()
    let host = "mac-a.local"
    StubMac.enqueue(host, "/remote/playback", StubMac.Reply(status: 401))
    StubMac.enqueue(host, "/remote/playback", StubMac.Reply(status: 409, body: "別の再生の最中です"))
    StubMac.enqueue(host, "/remote/playback", StubMac.Reply(body: "not json"))
    StubMac.enqueue(host, "/remote/playback", StubMac.Reply(fails: true))

    var failures: [MacPlaybackFailure] = []
    for _ in 0..<4 {
      do {
        _ = try await RemoteControlService.fetchState(serverAddress: macA, session: session())
      } catch {
        failures.append(MacPlaybackFailure(error))
      }
    }
    #expect(failures.count == 4)
    #expect(failures[0] == .authentication)
    #expect(failures[1] == .conflict("別の再生の最中です"))
    if case .other = failures[2] {} else { Issue.record("読めない JSON は .other: \(failures[2])") }
    #expect(failures[3] == .network, "タイムアウトはつながらない扱い")
  }

  @Test("状態の取得に失敗したら，理由をリモコンに出す")
  func refreshShowsErrors() async {
    StubMac.reset()
    stubMac(macA, playbackReplies: [StubMac.Reply(status: 401)])
    let model = makeViewModel()
    model.start(serverAddress: macA)
    await waitUntil { model.errorMessage != nil }
    #expect(model.errorMessage == RemoteControlServiceError.authenticationRequired.errorDescription)
    model.stop()
  }

  // MARK: - 差分切り替え再生の失敗を切り離す

  @Test("差分の API が無い古い ArkServer（404）でも，エラーを出さずに通常再生を操作できる")
  func missingVariantAPIDoesNotBreakTheRemote() async {
    StubMac.reset()
    // /remote/variant は積まない（代わりの Mac は 404 を返す）。
    StubMac.enqueue("mac-a.local", "/remote/playback", StubMac.Reply(body: playback(time: 12)))
    StubMac.enqueue("mac-a.local", "/remote/playback/command", StubMac.Reply(body: playback(time: 42)))
    let model = makeViewModel()
    model.start(serverAddress: macA)
    await waitUntil { model.playbackState.isAvailable }
    #expect(model.playbackState.currentTime == 12)
    #expect(model.variantState == .idle)
    #expect(model.errorMessage == nil)

    await model.send(action: .seekTo, value: 42)
    #expect(model.playbackState.currentTime == 42)
    #expect(model.errorMessage == nil)
    model.stop()
  }

  @Test("差分の取得がほかの理由で失敗したら，通常再生を反映したうえで理由も出す")
  func variantFailureKeepsPlaybackAndShowsTheReason() async {
    StubMac.reset()
    StubMac.enqueue("mac-a.local", "/remote/playback", StubMac.Reply(body: playback(time: 12)))
    StubMac.enqueue("mac-a.local", "/remote/variant", StubMac.Reply(status: 500, body: "差分の状態を読めません"))
    let model = makeViewModel()
    model.start(serverAddress: macA)
    await waitUntil { model.errorMessage != nil }
    #expect(model.playbackState.currentTime == 12)
    #expect(model.errorMessage == "差分の状態を読めません")
    model.stop()
  }

  @Test("古い ArkServer へ差分を送ったら，更新が要ることを伝える")
  func openingVariantsOnAnOldServerExplainsWhy() async {
    StubMac.reset()
    let model = makeViewModel()
    let opened = await model.openVariantOnMac(videoIDs: ["a", "b"], serverAddress: macA)
    #expect(!opened)
    #expect(model.errorMessage == RemoteControlServiceError.variantRemoteUnsupported.errorDescription)
  }

  // MARK: - 古い応答を捨てる（#7）

  @Test("操作の直後に，それより前に出した取得の遅い応答で表示が戻らない")
  func lateRefreshDoesNotRollBackACommand() async {
    StubMac.reset()
    stubMac(macA, playbackReplies: [
      StubMac.Reply(body: playback(time: 1)),                // 始めの取得
      StubMac.Reply(body: playback(time: 10), delay: 0.4),   // 遅れて返る取得
    ])
    StubMac.enqueue("mac-a.local", "/remote/playback/command", StubMac.Reply(body: playback(time: 50)))
    let model = makeViewModel()
    model.start(serverAddress: macA)
    await waitUntil { model.playbackState.currentTime == 1 }

    let lateRefresh = Task { await model.refresh() }
    try? await Task.sleep(nanoseconds: 50_000_000)
    await model.send(action: .seekTo, value: 50)
    #expect(model.playbackState.currentTime == 50)

    await lateRefresh.value
    #expect(model.playbackState.currentTime == 50, "古い取得（10 秒）で巻き戻らない")
    model.stop()
  }

  @Test("つなぐ先を替えたら，前の Mac の遅い応答を新しい Mac の表示に出さない")
  func responsesFromThePreviousServerAreDropped() async {
    StubMac.reset()
    stubMac(macA, playbackReplies: [StubMac.Reply(body: playback(time: 5, title: "A"), delay: 0.4)])
    stubMac(macB, playbackReplies: [StubMac.Reply(body: playback(time: 7, title: "B"))])
    let model = makeViewModel()

    model.start(serverAddress: macA)
    try? await Task.sleep(nanoseconds: 50_000_000)
    model.start(serverAddress: macB)
    await waitUntil { model.playbackState.title == "B" }
    try? await Task.sleep(nanoseconds: 500_000_000)

    #expect(model.playbackState.title == "B")
    model.stop()
  }

  @Test("画面を離れたら（止めたら），返ってくる途中の応答は反映しない")
  func stoppedModelIgnoresLateResponses() async {
    StubMac.reset()
    stubMac(macA, playbackReplies: [StubMac.Reply(body: playback(time: 9), delay: 0.3)])
    let model = makeViewModel()
    model.start(serverAddress: macA)
    try? await Task.sleep(nanoseconds: 50_000_000)
    model.stop()
    try? await Task.sleep(nanoseconds: 400_000_000)
    #expect(model.playbackState == .idle)
  }

  // MARK: - 「Macで再生」（#10）

  @Test("Macで再生：成功したときだけリモコンへ移る")
  func openingSucceedsAndMovesToTheRemote() async {
    StubMac.reset()
    stubMac(macA, playbackReplies: [StubMac.Reply(body: playback(time: 0))])
    StubMac.enqueue("mac-a.local", "/remote/playback/open", StubMac.Reply(body: "{}"))
    let controller = MacPlaybackController()
    var opened = 0

    await controller.play(videoID: "v1", albumID: "al", serverAddress: macA, remote: makeViewModel()) { opened += 1 }

    #expect(opened == 1)
    #expect(controller.failure == nil)
  }

  @Test("Macで再生：失敗したら移らずに理由を出し，再試行で同じ動画を送り直す")
  func failedOpeningShowsReasonAndRetries() async throws {
    StubMac.reset()
    stubMac(macA, playbackReplies: [StubMac.Reply(body: playback(time: 0))])
    StubMac.enqueue("mac-a.local", "/remote/playback/open", StubMac.Reply(status: 409, body: "別の再生の最中です"))
    StubMac.enqueue("mac-a.local", "/remote/playback/open", StubMac.Reply(body: "{}"))
    let controller = MacPlaybackController()
    let remote = makeViewModel()
    var opened = 0

    await controller.play(videoID: "v7", albumID: nil, serverAddress: macA, remote: remote) { opened += 1 }
    #expect(opened == 0, "失敗したらリモコンへ移らない")
    let failure = try #require(controller.failure)
    #expect(failure.reason == .conflict("別の再生の最中です"))

    await controller.retry(failure, remote: remote) { opened += 1 }
    #expect(opened == 1)
    #expect(controller.failure == nil)
    let opens = StubMac.requests.filter { $0.path == "/remote/playback/open" }
    #expect(opens.count == 2)
    #expect(opens.allSatisfy { $0.body.contains("\"videoID\":\"v7\"") }, "同じ動画を送り直す")
  }

  @Test("Macで再生：PIN が要るときは，PIN の入力へ進める理由になる")
  func authenticationFailureIsDistinct() async {
    StubMac.reset()
    StubMac.enqueue("mac-a.local", "/remote/playback/open", StubMac.Reply(status: 401))
    let controller = MacPlaybackController()
    await controller.play(videoID: "v1", albumID: nil, serverAddress: macA, remote: makeViewModel()) {}
    #expect(controller.failure?.reason == .authentication)
    #expect(controller.failure?.reason.title == "PINが必要です")
  }

  @Test("Macで再生：送っている間に重ねて押しても，1 回しか送らない")
  func openingIsNotDuplicated() async {
    StubMac.reset()
    StubMac.enqueue("mac-a.local", "/remote/playback/open", StubMac.Reply(body: "{}", delay: 0.3))
    stubMac(macA, playbackReplies: [StubMac.Reply(body: playback(time: 0))])
    let controller = MacPlaybackController()
    let remote = makeViewModel()
    var opened = 0

    async let first: Void = controller.play(videoID: "v1", albumID: nil, serverAddress: macA, remote: remote) { opened += 1 }
    try? await Task.sleep(nanoseconds: 50_000_000)
    await controller.play(videoID: "v1", albumID: nil, serverAddress: macA, remote: remote) { opened += 1 }
    await first

    #expect(opened == 1)
    #expect(StubMac.requests.filter { $0.path == "/remote/playback/open" }.count == 1)
  }
}
