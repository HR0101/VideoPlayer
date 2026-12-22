import Foundation
import Testing
@testable import VideoPlayer

/// iPhone のオンデマンド HLS 再生（HR0101/ArkServer#131）の純粋な部分．
struct RemoteHLSPlaybackTests {
  // MARK: URL

  @Test("マスタープレイリストの URL は /hls/:id/master.m3u8（PIN をクエリに付けない）")
  func masterPlaylistURL() {
    let id = "3F2504E0-4F89-11D3-9A0C-0305E82C3301"
    let url = RemoteHLSPlayback.masterPlaylistURL(address: "http://mac.local:8080", videoID: id)
    #expect(url?.absoluteString == "http://mac.local:8080/hls/\(id)/master.m3u8")
    #expect(url?.query == nil, "/hls は ?pin= を受け付けないので，認証は Cookie で渡す")
  }

  @Test("ID が空・/ を含むときは URL を作らない")
  func masterPlaylistURLRejectsOddIDs() {
    #expect(RemoteHLSPlayback.masterPlaylistURL(address: "http://mac.local:8080", videoID: "") == nil)
    #expect(RemoteHLSPlayback.masterPlaylistURL(address: "http://mac.local:8080", videoID: "a/../b") == nil)
  }

  // MARK: 覚える値

  @Test("HLS を選んだときだけ HLS を覚え，オリジナル・1080p はオリジナルとして覚える")
  func storedPreference() {
    #expect(RemoteHLSPlayback.storedPreference(afterSelecting: .hls) == .hls)
    #expect(RemoteHLSPlayback.storedPreference(afterSelecting: .original) == .original)
    #expect(RemoteHLSPlayback.storedPreference(afterSelecting: .proxy1080p) == .original)
  }

  @Test("保存した値の読み取り：無い・知らない値・1080p はオリジナル（今までの既定）")
  func preferenceFromRawValue() {
    #expect(RemoteHLSPlayback.preference(from: nil) == .original)
    #expect(RemoteHLSPlayback.preference(from: "") == .original)
    #expect(RemoteHLSPlayback.preference(from: "4k") == .original)
    #expect(RemoteHLSPlayback.preference(from: "1080p") == .original)
    #expect(RemoteHLSPlayback.preference(from: "original") == .original)
    #expect(RemoteHLSPlayback.preference(from: "hls") == .hls)
    // 保存と読み取りが往復する．
    for quality in RemotePlaybackQuality.allCases {
      let stored = RemoteHLSPlayback.storedPreference(afterSelecting: quality)
      #expect(RemoteHLSPlayback.preference(from: stored.rawValue) == stored)
    }
  }

  @Test("HLS を覚えていて，その動画で使えるときだけ HLS で始める")
  func initialQuality() {
    #expect(RemoteHLSPlayback.initialQuality(preference: .hls, availability: .available) == .hls)
    #expect(RemoteHLSPlayback.initialQuality(preference: .hls, availability: .unavailable) == .original)
    #expect(RemoteHLSPlayback.initialQuality(preference: .hls, availability: .unknown) == .original)
    #expect(RemoteHLSPlayback.initialQuality(preference: .original, availability: .available) == .original)
  }

  @Test("1080p の rawValue は既存の ?q= の値のまま")
  func rawValuesMatchServerQuery() {
    #expect(RemotePlaybackQuality.original.rawValue == "original")
    #expect(RemotePlaybackQuality.proxy1080p.rawValue == "1080p")
  }

  // MARK: 使えるかどうか

  @Test("200 で中身が #EXTM3U なら使える")
  func availableWhenPlaylist() {
    let body = Data("#EXTM3U\n#EXT-X-VERSION:7\n".utf8)
    #expect(RemoteHLSPlayback.availability(statusCode: 200, body: body) == .available)
    let withBOM = Data("\u{FEFF}#EXTM3U\n".utf8)
    #expect(RemoteHLSPlayback.availability(statusCode: 200, body: withBOM) == .available)
  }

  @Test("200 でもプレイリストでなければ使えない（古いサーバーが別のページを返したなど）")
  func unavailableWhenNotPlaylist() {
    #expect(RemoteHLSPlayback.availability(statusCode: 200, body: Data("<!DOCTYPE html>".utf8)) == .unavailable)
    #expect(RemoteHLSPlayback.availability(statusCode: 200, body: Data()) == .unavailable)
    #expect(RemoteHLSPlayback.availability(statusCode: 200, body: nil) == .unavailable)
  }

  @Test("404 は古いサーバー（または元ファイルの無い動画）なので選択肢を出さない")
  func unavailableWhenNotFound() {
    #expect(RemoteHLSPlayback.availability(statusCode: 404, body: Data("{\"error\":\"not_found\"}".utf8)) == .unavailable)
    #expect(RemoteHLSPlayback.availability(statusCode: 405, body: nil) == .unavailable)
  }

  @Test("401・503・通信の失敗は，HLS が無いとは言い切れないので unknown")
  func unknownOnTransientErrors() {
    #expect(RemoteHLSPlayback.availability(statusCode: 401, body: nil) == .unknown)
    #expect(RemoteHLSPlayback.availability(statusCode: 503, body: nil) == .unknown)
    #expect(RemoteHLSPlayback.availability(statusCode: 500, body: nil) == .unknown)
    #expect(RemoteHLSPlayback.availability(statusCode: nil, body: nil) == .unknown)
  }

  // MARK: 失敗したときの判断

  @Test("準備できたら HLS のまま，失敗・時間切れは元の画質に戻して知らせ，替わっていたら何もしない")
  func resolution() {
    #expect(RemoteHLSPlayback.resolution(for: .ready) == .keepHLS)
    #expect(RemoteHLSPlayback.resolution(for: .failed) == .fallBack(message: RemoteHLSPlayback.failedMessage))
    #expect(RemoteHLSPlayback.resolution(for: .timedOut) == .fallBack(message: RemoteHLSPlayback.timedOutMessage))
    #expect(RemoteHLSPlayback.resolution(for: .superseded) == .ignore)
    #expect(RemoteHLSPlayback.failedMessage != RemoteHLSPlayback.timedOutMessage, "遅いのか失敗したのかを分けて伝える")
  }

  @Test("準備を待つ上限は，サーバーがセグメントを待つ 45 秒より短い")
  func readyTimeoutIsShorterThanServerWait() {
    #expect(RemoteHLSPlayback.readyTimeout > 0)
    #expect(RemoteHLSPlayback.readyTimeout < 45)
  }
}
