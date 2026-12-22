import SwiftUI
import UIKit

/// Mac で再生中の動画を，iPhone の画面いっぱいのコマの帯でなぞって探す（HR0101/ArkServer#146）。
///
/// なぞっている間は手元のプレビューだけが動き，指を離した瞬間に Mac をその位置へシークする。
/// ピンチで時間軸を拡大・縮小でき，タップするとその位置へ飛ぶ。
struct FilmstripScrubberView: View {
  let serverAddress: String
  @ObservedObject var remote: RemoteControlViewModel

  @Environment(\.dismiss) private var dismiss
  @StateObject private var model: FilmstripScrubberViewModel

  private let stripHeight: CGFloat = 96
  /// 帯に並べるコマの最小の幅。これより細くなるときは間引く。
  private let minimumTileWidth: CGFloat = 64

  init(serverAddress: String, remote: RemoteControlViewModel) {
    self.serverAddress = serverAddress
    self.remote = remote
    _model = StateObject(wrappedValue: FilmstripScrubberViewModel(serverAddress: serverAddress))
  }

  private var playback: RemotePlaybackState { remote.playbackState }

  var body: some View {
    ZStack {
      Color.black.ignoresSafeArea()
      VStack(spacing: 0) {
        topBar
        content
      }
    }
    .preferredColorScheme(.dark)
    .task(id: playback.videoID) {
      guard let videoID = playback.videoID else { return }
      await model.load(videoID: videoID, startAt: playback.currentTime)
    }
    .onChange(of: playback.currentTime) { _, time in
      model.macTimeChanged(time)
    }
    .sensoryFeedback(.selection, trigger: model.currentTileIndex) { _, _ in
      // Mac についていって進むときは鳴らさない。指で動かしてコマをまたいだときだけ軽く。
      !model.followsMac
    }
  }

  // MARK: - 上の帯

  private var topBar: some View {
    HStack(spacing: 12) {
      Button {
        dismiss()
      } label: {
        Image(systemName: "xmark")
          .font(.system(size: 17, weight: .semibold))
          .foregroundStyle(.white)
          .frame(width: 40, height: 40)
          .background(Color.white.opacity(0.14), in: Circle())
      }
      .accessibilityLabel("閉じる")

      Text(playback.title ?? "Macで再生中の動画")
        .font(.headline)
        .foregroundStyle(.white)
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)

      if model.loadState == .ready, !model.followsMac {
        Button {
          model.returnToMacPosition(playback.currentTime)
        } label: {
          Label("Macの位置", systemImage: "arrow.uturn.backward")
            .font(.subheadline.weight(.semibold))
        }
        .foregroundStyle(Color.appGold)
        .accessibilityHint("Mac で再生している位置に戻します")
      }
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 8)
  }

  // MARK: - 本体

  @ViewBuilder
  private var content: some View {
    if !playback.isAvailable || playback.videoID == nil {
      message(icon: "display", title: "Macで再生していません", text: "Mac で動画を再生してから開いてください．")
    } else {
      switch model.loadState {
      case .loading:
        Spacer()
        ProgressView("フィルムストリップを準備中…")
          .tint(Color.appGold)
          .foregroundStyle(.white)
        Spacer()
      case .unavailable:
        message(
          icon: "film.stack",
          title: "この Mac では使えません",
          text: "Mac の Ark Server が古いか，この動画のファイルが見つかりません．Ark Server を新しくするとフィルムストリップで探せます．"
        )
      case .failed(let text):
        message(icon: "exclamationmark.triangle", title: "読み込めませんでした", text: text) {
          Task { await model.retry(startAt: playback.currentTime) }
        }
      case .ready:
        scrubber
      }
    }
  }

  private var scrubber: some View {
    VStack(spacing: 20) {
      Spacer(minLength: 8)
      preview
      timeReadout
      Spacer(minLength: 8)
      zoomBar
      strip
      Text("なぞって探す・指を離すと Mac がその位置へ移ります・ピンチで拡大")
        .font(.caption)
        .foregroundStyle(.white.opacity(0.6))
        .multilineTextAlignment(.center)
        .padding(.horizontal, 24)
        .padding(.bottom, 16)
        .accessibilityHidden(true)
    }
    // ピンチは帯の上だけだと 2 本指が収まりにくいので，画面のどこでも効くようにする（真ん中を軸に拡大・縮小）。
    .contentShape(Rectangle())
    .simultaneousGesture(
      MagnifyGesture()
        .onChanged { value in model.pinchChanged(magnification: value.magnification) }
        .onEnded { _ in model.pinchEnded() }
    )
  }

  private var preview: some View {
    ZStack {
      Color.white.opacity(0.06)
      if let index = model.currentTileIndex, let image = model.tileImages[index] {
        Image(uiImage: image)
          .resizable()
          .interpolation(.medium)
          .scaledToFit()
      } else {
        ProgressView().tint(Color.appGold)
      }
    }
    .aspectRatio(16 / 9, contentMode: .fit)
    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    .padding(.horizontal, 16)
    .accessibilityHidden(true)
  }

  private var timeReadout: some View {
    VStack(spacing: 6) {
      Text(FilmstripTimeFormat.text(model.previewSeconds, showsTenths: model.showsTenths))
        .font(.system(size: 56, weight: .bold, design: .rounded).monospacedDigit())
        .foregroundStyle(.white)
        .contentTransition(.numericText())
        .lineLimit(1)
        .minimumScaleFactor(0.5)
      Text("/ " + FilmstripTimeFormat.text(model.timeline?.duration ?? playback.duration))
        .font(.subheadline.monospacedDigit())
        .foregroundStyle(.white.opacity(0.6))
      Label(
        model.followsMac ? "Macの再生位置" : "指を離すと Mac がここへ移ります",
        systemImage: model.followsMac ? "display" : "hand.draw"
      )
      .font(.caption.weight(.medium))
      .foregroundStyle(model.followsMac ? .white.opacity(0.6) : Color.appGold)
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("表示中の位置")
    .accessibilityValue(FilmstripTimeFormat.spoken(model.previewSeconds))
  }

  /// ピンチのほかに，ボタンでも拡大・縮小できるようにする（片手のとき・ピンチが苦手なとき用）。
  private var zoomBar: some View {
    HStack(spacing: 16) {
      Button { model.zoom(in: false) } label: {
        Image(systemName: "minus.magnifyingglass")
      }
      .accessibilityLabel("時間軸を縮小")
      .disabled(isAtSpanLimit(maximum: true))

      Text("帯の幅 " + FilmstripTimeFormat.text(model.timeline?.clampSpan(model.span) ?? model.span))
        .font(.caption.monospacedDigit())
        .foregroundStyle(.white.opacity(0.7))
        .accessibilityLabel("帯の幅 " + FilmstripTimeFormat.spoken(model.span))

      Button { model.zoom(in: true) } label: {
        Image(systemName: "plus.magnifyingglass")
      }
      .accessibilityLabel("時間軸を拡大")
      .disabled(isAtSpanLimit(maximum: false))
    }
    .font(.system(size: 18, weight: .semibold))
    .foregroundStyle(.white)
  }

  private func isAtSpanLimit(maximum: Bool) -> Bool {
    guard let timeline = model.timeline else { return true }
    let span = timeline.clampSpan(model.span)
    return maximum ? span >= timeline.maximumSpan : span <= timeline.minimumSpan
  }

  // MARK: - コマの帯

  private var strip: some View {
    GeometryReader { proxy in
      let width = proxy.size.width
      let tiles = model.timeline?.visibleTiles(
        center: model.previewSeconds,
        span: model.span,
        width: width,
        minimumTileWidth: minimumTileWidth
      ) ?? []

      ZStack(alignment: .topLeading) {
        Color.white.opacity(0.05)
        ForEach(tiles, id: \.tileIndex) { tile in
          tileView(tile)
            .frame(width: max(tile.width - 1, 1), height: stripHeight)
            .clipped()
            .offset(x: tile.x)
        }
        // 再生位置の線（真ん中に固定し，帯のほうが動く）
        Rectangle()
          .fill(Color.appGold)
          .frame(width: 3, height: stripHeight + 16)
          .offset(x: width / 2 - 1.5, y: -8)
          .shadow(color: .black.opacity(0.6), radius: 2)
      }
      .frame(width: width, height: stripHeight)
      .contentShape(Rectangle())
      .gesture(
        DragGesture(minimumDistance: 0)
          .onChanged { value in
            model.dragChanged(translation: value.translation.width, width: width)
          }
          .onEnded { value in
            if let seconds = model.dragEnded(
              translation: value.translation.width,
              location: value.location.x,
              width: width
            ) {
              commitSeek(to: seconds)
            }
          }
      )
      .onChange(of: tiles.map(\.tileIndex), initial: true) { _, indices in
        model.requestSheets(forTiles: indices)
      }
    }
    .frame(height: stripHeight)
    .accessibilityElement()
    .accessibilityLabel("フィルムストリップ")
    .accessibilityValue(FilmstripTimeFormat.spoken(model.previewSeconds))
    .accessibilityHint("上下にスワイプして位置を動かし，ダブルタップで Mac をこの位置へ移します")
    .accessibilityAdjustableAction { direction in
      switch direction {
      case .increment: model.adjustByAccessibilityStep(forward: true)
      case .decrement: model.adjustByAccessibilityStep(forward: false)
      @unknown default: break
      }
    }
    .accessibilityAction {
      commitSeek(to: model.previewSeconds)
    }
    .accessibilityAction(named: "時間軸を拡大") { model.zoom(in: true) }
    .accessibilityAction(named: "時間軸を縮小") { model.zoom(in: false) }
  }

  @ViewBuilder
  private func tileView(_ tile: FilmstripVisibleTile) -> some View {
    if let image = model.tileImages[tile.tileIndex] {
      Image(uiImage: image)
        .resizable()
        .scaledToFill()
    } else {
      Color.white.opacity(0.1)
    }
  }

  // MARK: - Mac へ送る

  private func commitSeek(to seconds: Double) {
    Haptics.light()
    Task {
      await remote.send(action: .seekTo, value: seconds)
      model.didCommitSeek()
    }
  }

  // MARK: - 部品

  @ViewBuilder
  private func message(icon: String, title: String, text: String, retry: (() -> Void)? = nil) -> some View {
    Spacer()
    VStack(spacing: 12) {
      Image(systemName: icon)
        .font(.system(size: 40, weight: .light))
        .foregroundStyle(.white.opacity(0.7))
      Text(title)
        .font(.headline)
        .foregroundStyle(.white)
      Text(text)
        .font(.subheadline)
        .foregroundStyle(.white.opacity(0.7))
        .multilineTextAlignment(.center)
      if let retry {
        Button("再試行", action: retry)
          .buttonStyle(AppPrimaryButtonStyle())
          .padding(.top, 8)
      }
    }
    .padding(.horizontal, 32)
    Spacer()
  }
}
