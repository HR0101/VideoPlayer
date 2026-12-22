import MediaServerKit
import SwiftUI
import UIKit

// MARK: - ショートの縦スワイプ（通常・お気に入りで共通）

/// ショートの 1 枚ずつ縦にめくる入れ物。
///
/// 滑らかにするための決まり：
/// - 前後の 1 枚（サムネイル）は，ドラッグを始める前から上下に置いておく（指を動かした瞬間に絵が出る）。
/// - 指を離したときの速さをそのまま引き継いでめくり，めくり終えた瞬間に動画を切り替える（決め打ちの待ち時間を使わない）。
/// - 切り替えた直後は，次の動画が映るまで同じサムネイルで覆う。サムネイルは覚えておくので，ちらつかない。
/// - 前後が無い端では，引っぱりに抵抗を付けて戻す。
struct ShortsPagingContainer<Page: View>: View {
  let previous: RemoteVideoInfo?
  let current: RemoteVideoInfo?
  let next: RemoteVideoInfo?
  let serverAddress: String
  /// 動画を画面いっぱいに広げて見せているか（サムネイルも同じ見せ方にして，切り替えで絵がずれないように）。
  let fillsScreen: Bool
  let isLoading: Bool
  let isScrubbing: Bool
  let onNext: () -> Void
  let onPrevious: () -> Void
  @ViewBuilder let page: () -> Page

  @State private var dragOffset: CGFloat = 0
  @State private var isTransitioning = false
  @State private var coverVideo: RemoteVideoInfo?
  @State private var pageHeight: CGFloat = UIScreen.main.bounds.height

  var body: some View {
    GeometryReader { geo in
      ZStack {
        if let previous {
          ShortsPreviewPage(video: previous, serverAddress: serverAddress, fillsScreen: fillsScreen)
            .offset(y: dragOffset - geo.size.height)
            .id("previous-\(previous.id)")
        }
        if let next {
          ShortsPreviewPage(video: next, serverAddress: serverAddress, fillsScreen: fillsScreen)
            .offset(y: dragOffset + geo.size.height)
            .id("next-\(next.id)")
        }
        page()
          .offset(y: dragOffset)
        if let coverVideo {
          ShortsPreviewPage(video: coverVideo, serverAddress: serverAddress, fillsScreen: fillsScreen)
            .allowsHitTesting(false)
            .transition(.opacity)
        }
      }
      .frame(width: geo.size.width, height: geo.size.height)
      .clipped()
      .onAppear { pageHeight = geo.size.height }
      .onChange(of: geo.size.height) { _, height in pageHeight = height }
    }
    .ignoresSafeArea()
    .contentShape(Rectangle())
    .gesture(
      DragGesture(minimumDistance: 8)
        .onChanged(updateDrag)
        .onEnded(finishDrag)
    )
    .onChange(of: isLoading) { _, loading in
      if !loading { hideCoverSoon() }
    }
  }

  // MARK: ドラッグ

  private func updateDrag(_ value: DragGesture.Value) {
    guard !isScrubbing, !isTransitioning else { return }
    let dy = value.translation.height
    guard abs(dy) > abs(value.translation.width) else { return }
    // 前後が無い向きは，引っぱりに抵抗を付ける（端だと分かるように）。
    let hasNeighbor = dy < 0 ? next != nil : previous != nil
    dragOffset = hasNeighbor ? dy : dy * 0.25
  }

  private func finishDrag(_ value: DragGesture.Value) {
    guard !isScrubbing, !isTransitioning else {
      settleBack(velocity: 0)
      return
    }
    let dy = value.translation.height
    let velocity = value.velocity.height
    guard abs(dy) > abs(value.translation.width) else {
      settleBack(velocity: velocity)
      return
    }
    // 画面の 1/4 以上動かしたか，速くはらったらめくる（その向きに前後があるときだけ）。
    let flick: CGFloat = 650
    let goesNext = dy <= 0 && (dy < -pageHeight * 0.25 || velocity < -flick) && next != nil
    let goesPrevious = dy >= 0 && (dy > pageHeight * 0.25 || velocity > flick) && previous != nil
    if goesNext {
      turnPage(toNext: true, velocity: velocity)
    } else if goesPrevious {
      turnPage(toNext: false, velocity: velocity)
    } else {
      settleBack(velocity: velocity)
    }
  }

  /// 指の速さを引き継いでめくり，めくり終えた瞬間に動画を切り替える。
  private func turnPage(toNext: Bool, velocity: CGFloat) {
    isTransitioning = true
    let target = toNext ? -pageHeight : pageHeight
    let remaining = target - dragOffset
    let cover = toNext ? next : previous
    let animation = Animation.interpolatingSpring(
      duration: 0.32, bounce: 0,
      initialVelocity: remaining == 0 ? 0 : Double(velocity / remaining)
    )
    withAnimation(animation, completionCriteria: .logicallyComplete) {
      dragOffset = target
    } completion: {
      // めくり終えた画面と同じ絵で覆ってから，動画を切り替えて位置を戻す（見た目は動かない）。
      var transaction = Transaction()
      transaction.disablesAnimations = true
      withTransaction(transaction) {
        coverVideo = cover
        if toNext { onNext() } else { onPrevious() }
        dragOffset = 0
      }
      isTransitioning = false
      Haptics.light()
      hideCoverSoon()
    }
  }

  private func settleBack(velocity: CGFloat) {
    let remaining = -dragOffset
    withAnimation(.interpolatingSpring(
      duration: 0.35, bounce: 0.15,
      initialVelocity: remaining == 0 ? 0 : Double(velocity / remaining)
    )) {
      dragOffset = 0
    }
  }

  /// 次の動画が映りはじめたら，覆いを外す。
  private func hideCoverSoon() {
    guard coverVideo != nil else { return }
    Task { @MainActor in
      try? await Task.sleep(nanoseconds: 120_000_000)
      guard !isLoading else { return }
      withAnimation(.easeOut(duration: 0.2)) { coverVideo = nil }
    }
  }
}

// MARK: - 前後の 1 枚（サムネイル）

/// めくる途中と，切り替えた直後に出す 1 枚。タイトルは出さない（「詳細」で見る）。
struct ShortsPreviewPage: View {
  let video: RemoteVideoInfo
  let serverAddress: String
  var fillsScreen: Bool = false

  var body: some View {
    ZStack {
      Color.black
      ShortsThumbnail(video: video, serverAddress: serverAddress, fillsScreen: fillsScreen)
    }
    .ignoresSafeArea()
  }
}

/// サムネイル。一度読んだものは覚えておき，同じ動画なら待たずに出す（切り替えでちらつかないように）。
struct ShortsThumbnail: View {
  let video: RemoteVideoInfo
  let serverAddress: String
  let fillsScreen: Bool
  @State private var image: UIImage?
  @State private var failed = false

  private var url: URL? {
    ServerAuth.mediaURL(address: serverAddress, path: "/thumbnail/\(video.id)", query: [URLQueryItem(name: "original", value: "true")])
  }

  var body: some View {
    GeometryReader { geo in
      Group {
        if let image = image ?? url.flatMap(ShortsThumbnailCache.image(for:)) {
          Image(uiImage: image)
            .resizable()
            .aspectRatio(contentMode: fillsScreen ? .fill : .fit)
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
        } else if failed {
          Image(systemName: "film").font(.system(size: 60, weight: .light)).foregroundStyle(.white.opacity(0.35))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          ProgressView().tint(.white).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      }
    }
    .task(id: video.id) {
      guard let url, ShortsThumbnailCache.image(for: url) == nil else { return }
      if let loaded = await ShortsThumbnailCache.load(url, address: serverAddress) {
        image = loaded
      } else {
        failed = true
      }
    }
    .accessibilityHidden(true)
  }
}

/// ショートのサムネイルを覚えておく場所（メモリ。足りなくなれば OS が捨てる）。
@MainActor
enum ShortsThumbnailCache {
  private static let cache: NSCache<NSURL, UIImage> = {
    let cache = NSCache<NSURL, UIImage>()
    cache.countLimit = 40
    return cache
  }()

  static func image(for url: URL) -> UIImage? {
    cache.object(forKey: url as NSURL)
  }

  static func load(_ url: URL, address: String) async -> UIImage? {
    if let cached = image(for: url) { return cached }
    guard let (data, response) = try? await URLSession.shared.data(for: ServerAuth.request(url, address: address)),
          (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
    // 大きな画像の展開は，画面の動きを止めないよう裏で行う。
    let decoded = await Task.detached(priority: .userInitiated) { () -> UIImage? in
      UIImage(data: data)?.preparingForDisplay()
    }.value
    if let decoded { cache.setObject(decoded, forKey: url as NSURL) }
    return decoded
  }
}
