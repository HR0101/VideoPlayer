import Foundation

/// 一覧の「Macで再生」を受け持つ（#10）。
/// 成功したときだけリモコンへ移り，失敗したら操作した画面に理由と「再試行」を出す。送信中は重ねて送らない。
@MainActor
final class MacPlaybackController: ObservableObject {
  /// 失敗した 1 回分（再試行で同じ動画を送り直すために，送った中身も持つ）。
  struct Failure: Identifiable, Equatable {
    let id = UUID()
    let videoID: String
    let albumID: String?
    var startSeconds: Double? = nil
    let serverAddress: String
    let reason: MacPlaybackFailure
  }

  @Published private(set) var isOpening = false
  @Published var failure: Failure?
  /// PIN が要るときに，PIN の入力を出す。
  @Published var isShowingPINEntry = false

  func play(
    videoID: String,
    albumID: String?,
    startSeconds: Double? = nil,
    serverAddress: String,
    remote: RemoteControlViewModel,
    onOpened: () -> Void
  ) async {
    guard !isOpening else { return }
    isOpening = true
    defer { isOpening = false }
    failure = nil

    switch await remote.openOnMac(
      videoID: videoID, albumID: albumID, startSeconds: startSeconds, serverAddress: serverAddress
    ) {
    case .opened:
      onOpened()
    case .busy:
      break
    case .failed(let reason):
      failure = Failure(
        videoID: videoID, albumID: albumID, startSeconds: startSeconds,
        serverAddress: serverAddress, reason: reason
      )
    }
  }

  /// 失敗した動画を，同じ中身で送り直す。
  func retry(_ last: Failure, remote: RemoteControlViewModel, onOpened: () -> Void) async {
    await play(
      videoID: last.videoID, albumID: last.albumID, startSeconds: last.startSeconds,
      serverAddress: last.serverAddress,
      remote: remote, onOpened: onOpened
    )
  }
}
