import Foundation

/// 遠隔再生の画質．`rawValue` は `/video/:id?q=` に渡す値と同じ（HLS は別のルートを使う）．
enum RemotePlaybackQuality: String, CaseIterable, Sendable {
    /// 元のファイルをそのまま（既定）．
    case original
    /// サーバー全体で 1 本だけ持てる 1080p プロキシ（`/video/:id/prepare?q=1080p`）．
    case proxy1080p = "1080p"
    /// オンデマンド HLS（`/hls/:id/master.m3u8`．HR0101/ArkServer#131）．段はプレイヤーが回線に合わせて選ぶ．
    case hls

    /// 画質メニューの項目名．
    var menuTitle: String {
        switch self {
        case .original: return "オリジナル"
        case .proxy1080p: return "1080p (軽量・変換)"
        case .hls: return "自動（HLS）"
        }
    }

    /// 画質ボタンに出す短い名前．
    var badgeLabel: String {
        switch self {
        case .original: return "標準"
        case .proxy1080p: return "1080p"
        case .hls: return "自動"
        }
    }
}

/// オンデマンド HLS 再生の純粋な部分（URL・覚える値・使えるかどうか・失敗したときの判断）．
///
/// 認証について：AVPlayer はマスタープレイリストのあと，段のプレイリスト・初期化セグメント・
/// セグメントを自分で取りに行くので，そのすべてに PIN が要る．サーバーの `/hls/...` は `?pin=` を受け付けず，
/// `X-Auth-PIN` ヘッダか `pin` Cookie だけを見る．ヘッダを AVURLAsset に渡す `AVURLAssetHTTPHeaderFieldsKey` は
/// 非公開のキーで App Store の審査で問題になりうるため使わない．代わりに，`/login` で受け取った `pin` Cookie を
/// 公開 API の `AVURLAssetHTTPCookiesKey` で渡す（`ServerAuth.mediaAsset`．`/video/:id` の再生と同じ仕組み）．
/// Cookie は path が `/`・domain が接続先のホストなので，相対 URI で取りに行く段・セグメントにも付く．
/// `AVAssetResourceLoaderDelegate` で全部を代わりに取る方法もあるが，HLS では独自スキームへの書き換えが要り，
/// AVPlayer の帯域の見積もり（段の自動切り替え）も効かなくなるので選ばない．
enum RemoteHLSPlayback {
    /// 選んだ画質を覚えておく `UserDefaults` の鍵．
    static let preferenceKey = "remotePlaybackQualityPreference"

    /// HLS が再生できる状態になるのを待つ上限（秒）．サーバーはセグメントを最大 45 秒待ってから 503 を返すが，
    /// 見ている人をそこまで待たせず，間に合わなければオリジナルのまま見続けてもらう．
    static let readyTimeout: TimeInterval = 20

    /// マスタープレイリストの URL．段・セグメントの URI はこれからの相対なので，これだけをプレイヤーに渡す．
    static func masterPlaylistURL(address: String, videoID: String) -> URL? {
        guard !videoID.isEmpty,
              let encoded = videoID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              !encoded.contains("/") else { return nil }
        return ServerAuth.mediaURL(address: address, path: "/hls/\(encoded)/master.m3u8")
    }

    // MARK: 覚える値

    /// 選んだあとに覚えておく値．HLS を選んだときだけ HLS を覚える．
    /// 1080p プロキシは，動画を替えるたびにオリジナルへ戻す今の作りのまま覚えない（毎回の変換待ちを避けるため）．
    static func storedPreference(afterSelecting quality: RemotePlaybackQuality) -> RemotePlaybackQuality {
        quality == .hls ? .hls : .original
    }

    /// 保存してある値を読む．無い・知らない値・1080p はオリジナル（今までの既定のまま）．
    static func preference(from raw: String?) -> RemotePlaybackQuality {
        guard let raw, let quality = RemotePlaybackQuality(rawValue: raw) else { return .original }
        return storedPreference(afterSelecting: quality)
    }

    /// 動画を開いた・替えたあとに使う画質．HLS を覚えていて，その動画で HLS が使えるときだけ HLS．
    static func initialQuality(preference: RemotePlaybackQuality, availability: Availability) -> RemotePlaybackQuality {
        preference == .hls && availability == .available ? .hls : .original
    }

    // MARK: 使えるかどうか

    /// その動画で HLS を使えるか．`/server/status` には HLS の有無が出ないので，
    /// 動画を開いたときにマスタープレイリストを 1 回取って確かめる（小さなテキストで，変換は始まらない）．
    enum Availability: Equatable, Sendable {
        /// まだ確かめていない・確かめられなかった（選択肢は出さない）．
        case unknown
        case available
        /// サーバーが古くて `/hls/...` が無い，または写真・元ファイルの無い動画（選択肢は出さない）．
        case unavailable
    }

    /// マスタープレイリストを取った結果から判断する．
    /// 200 でも中身が HLS のプレイリストでなければ（古いサーバーが別のページを返したなど）使えないとみなす．
    static func availability(statusCode: Int?, body: Data?) -> Availability {
        switch statusCode {
        case 200?:
            guard let body, let text = String(data: body.prefix(64), encoding: .utf8) else { return .unavailable }
            let head = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
            return head.hasPrefix("#EXTM3U") ? .available : .unavailable
        case 404?, 405?, 501?:
            return .unavailable
        default:
            // 401・503・通信の失敗などは，HLS が無いとは言い切れない．選択肢は出さないが，次の動画でまた確かめる．
            return .unknown
        }
    }

    // MARK: 切り替えの結果

    /// HLS へ切り替えようとした結果．
    enum SwitchOutcome: Equatable, Sendable {
        /// 再生できる状態になり，再生位置をそろえて切り替えた．
        case ready
        /// プレイリスト・セグメントを読めなかった．
        case failed
        /// `readyTimeout` までに再生できる状態にならなかった．
        case timedOut
        /// 待っている間に別の動画・別の画質へ替わった．
        case superseded
    }

    /// 切り替えの結果をどう扱うか．
    enum Resolution: Equatable, Sendable {
        /// HLS のまま．
        case keepHLS
        /// 切り替える前の画質に戻し，理由を見せる（裏で読み込んでいただけなので，再生は止まっていない）．
        case fallBack(message: String)
        /// 何もしない（すでにほかの操作に替わっている）．
        case ignore
    }

    static func resolution(for outcome: SwitchOutcome) -> Resolution {
        switch outcome {
        case .ready: return .keepHLS
        case .failed: return .fallBack(message: failedMessage)
        case .timedOut: return .fallBack(message: timedOutMessage)
        case .superseded: return .ignore
        }
    }

    /// 準備の途中で読めなかったとき（切り替える前の画質のまま見続けている）．
    static let failedMessage = "HLS で再生できなかったため，元の画質のまま再生しています"
    /// 準備が `readyTimeout` までに終わらなかったとき．
    static let timedOutMessage = "HLS の準備に時間がかかっているため，元の画質のまま再生しています"
    /// HLS で再生し始めたあとに読めなくなったとき（セグメントの取得が続けて失敗したなど）．オリジナルを読み直す．
    static let lostMessage = "HLS で再生できなくなったため，オリジナルに戻しました"
}
