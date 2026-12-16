import MediaServerKit
import SwiftUI

// MARK: - スワイプで仕分ける（#132）
//
// 1 枚ずつカードで出し，右で残す・左でゴミ箱・上でお気に入り・下で別のアルバムへ移す。
// 決めている間はサーバーに何も送らず，最後に結果を確かめてからまとめて反映する（戻すも自由）。
// アルバムの中身と，差分動画の束の，どちらにも使う（束のときは移動を出さない）。

struct SwipeSortView: View {
  let title: String
  let serverAddress: String
  /// 仕分けるアルバム（移動元・ゴミ箱に入れる元）。
  let sourceAlbumID: String
  /// 移せるアルバム。空なら移動を出さない。
  let moveTargets: [RemoteAlbumInfo]
  /// 反映し終えたときに呼ぶ（一覧を読み直すため）。
  var onApplied: () -> Void = {}

  @Environment(\.dismiss) private var dismiss
  @State private var session: SwipeSortSession
  @State private var drag: CGSize = .zero
  @State private var exitOffset: CGSize = .zero
  @State private var moveTarget: RemoteAlbumInfo?
  @State private var isPickingTarget = false
  /// 移動先を選んだら，そのまま今の 1 枚を移す。
  @State private var movesAfterPicking = false
  @State private var isShowingSummary = false
  @State private var isConfirmingClose = false
  @State private var previewing: RemoteVideoInfo?

  init(
    title: String, serverAddress: String, sourceAlbumID: String, session: SwipeSortSession,
    moveTargets: [RemoteAlbumInfo] = [], onApplied: @escaping () -> Void = {}
  ) {
    self.title = title
    self.serverAddress = serverAddress
    self.sourceAlbumID = sourceAlbumID
    self.moveTargets = moveTargets
    self.onApplied = onApplied
    _session = State(initialValue: session)
  }

  private var allowsMove: Bool { !moveTargets.isEmpty }
  private static let threshold: CGFloat = 110

  var body: some View {
    NavigationStack {
      VStack(spacing: 16) {
        header
        stage
        SwipeSortActionBar(
          allowsMove: allowsMove,
          canUndo: session.canUndo,
          isFinished: session.isFinished,
          perform: perform,
          undo: undo
        )
      }
      .padding(.horizontal, 16)
      .padding(.bottom, 8)
      .background(Color.appDarkBackground.ignoresSafeArea())
      .navigationTitle(title)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { toolbar }
    }
    .sheet(isPresented: $isPickingTarget, onDismiss: { movesAfterPicking = false }) { targetPicker }
    .sheet(isPresented: $isShowingSummary) {
      SwipeSortSummaryView(
        session: session, moveTargets: moveTargets,
        applier: .server(address: serverAddress, sourceAlbumID: sourceAlbumID),
        onDone: finish
      )
    }
    .fullScreenCover(item: $previewing) { video in
      if let url = ServerAuth.mediaURL(address: serverAddress, path: "/video/\(video.id)") {
        CustomVideoPlayerContainer(videoURL: url, remote: (serverAddress, video.id))
      }
    }
    .confirmationDialog("仕分けをやめますか？", isPresented: $isConfirmingClose, titleVisibility: .visible) {
      Button("反映せずに閉じる", role: .destructive) { dismiss() }
      Button("結果を確かめて反映") { isShowingSummary = true }
    } message: {
      Text("決めた \(session.currentIndex) 枚は，反映しないと消えます．")
    }
  }

  @ToolbarContentBuilder
  private var toolbar: some ToolbarContent {
    ToolbarItem(placement: .cancellationAction) {
      Button("閉じる") {
        if session.canUndo { isConfirmingClose = true } else { dismiss() }
      }
    }
    ToolbarItem(placement: .confirmationAction) {
      Button("反映") { isShowingSummary = true }
        .disabled(!session.canUndo)
    }
  }

  private var header: some View {
    VStack(spacing: 8) {
      ProgressView(value: Double(session.currentIndex), total: Double(max(session.cards.count, 1)))
        .tint(Color.appGold)
      HStack {
        Text("\(min(session.currentIndex + 1, session.cards.count)) / \(session.cards.count)")
          .font(.caption.monospacedDigit())
          .foregroundStyle(Color.appTextSecondary)
        Spacer()
        if allowsMove {
          Button {
            movesAfterPicking = false
            isPickingTarget = true
          } label: {
            Label(moveTarget.map { "移動先: \($0.name)" } ?? "移動先を選ぶ", systemImage: "folder")
              .font(.caption)
              .lineLimit(1)
          }
        }
      }
    }
    .padding(.top, 8)
  }

  @ViewBuilder
  private var stage: some View {
    ZStack {
      if let card = session.current {
        SwipeSortCardView(
          card: card, serverAddress: serverAddress, drag: drag,
          stamp: stamp(for: drag), preview: { previewing = card.video }
        )
        .id(card.id)
        .offset(drag)
        .rotationEffect(.degrees(Double(drag.width / 20)))
        .gesture(dragGesture)
        .transition(.asymmetric(insertion: .scale(scale: 0.94).combined(with: .opacity),
                                removal: .offset(exitOffset).combined(with: .opacity)))
        .accessibilityElement(children: .combine)
        .accessibilityHint("右で残す，左でゴミ箱，上でお気に入り\(allowsMove ? "，下で移動" : "")")
        .accessibilityActions { accessibilityActions }
      } else {
        SwipeSortFinishedView(count: session.cards.count) { isShowingSummary = true }
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  @ViewBuilder
  private var accessibilityActions: some View {
    Button("残す") { perform(.keep) }
    Button("ゴミ箱") { perform(.trash) }
    Button("お気に入り") { perform(.favorite) }
    if allowsMove { Button("移動") { requestMove() } }
    if session.canUndo { Button("1 枚戻す") { undo() } }
  }

  private var dragGesture: some Gesture {
    DragGesture()
      .onChanged { drag = $0.translation }
      .onEnded { value in
        let move = value.translation
        let limit = Self.threshold
        if abs(move.width) > limit, abs(move.width) > abs(move.height) {
          perform(move.width > 0 ? .keep : .trash)
        } else if move.height < -limit {
          perform(.favorite)
        } else if move.height > limit, allowsMove {
          requestMove()
        } else {
          withArkAnimation(ArkMotion.snappy) { drag = .zero }
        }
      }
  }

  /// 引いている向きに出す印。
  private func stamp(for drag: CGSize) -> SwipeSortStamp? {
    let limit = Self.threshold
    if abs(drag.width) > abs(drag.height) {
      guard abs(drag.width) > 24 else { return nil }
      return SwipeSortStamp(kind: drag.width > 0 ? .keep : .trash, strength: min(1, abs(drag.width) / limit))
    }
    if drag.height < -24 { return SwipeSortStamp(kind: .favorite, strength: min(1, -drag.height / limit)) }
    if drag.height > 24, allowsMove { return SwipeSortStamp(kind: .move, strength: min(1, drag.height / limit)) }
    return nil
  }

  /// 移動先が決まっていなければ，先に選んでもらう。
  private func requestMove() {
    guard allowsMove else { return }
    if let target = moveTarget {
      perform(.move(albumID: target.id))
    } else {
      withArkAnimation(ArkMotion.snappy) { drag = .zero }
      movesAfterPicking = true
      isPickingTarget = true
    }
  }

  /// 移動は，選んである移動先へ移す（ボタンからは行き先なしで来る）。
  private func perform(_ requested: SwipeSortDecision) {
    var decision = requested
    if case .move = requested {
      guard let target = moveTarget else { requestMove(); return }
      decision = .move(albumID: target.id)
    }
    guard !session.isFinished else { return }
    Haptics.light()
    exitOffset = Self.exit(for: decision)
    withArkAnimation(ArkMotion.standard) {
      session.decide(decision)
      drag = .zero
    }
  }

  private func undo() {
    exitOffset = .zero
    withArkAnimation(ArkMotion.standard) { session.undo() }
  }

  private static func exit(for decision: SwipeSortDecision) -> CGSize {
    switch decision {
    case .keep: return CGSize(width: 600, height: 0)
    case .trash: return CGSize(width: -600, height: 0)
    case .favorite: return CGSize(width: 0, height: -800)
    case .move: return CGSize(width: 0, height: 800)
    }
  }

  private var targetPicker: some View {
    NavigationStack {
      List(moveTargets) { album in
        Button {
          moveTarget = album
          let commit = movesAfterPicking
          isPickingTarget = false
          if commit { perform(.move(albumID: album.id)) }
        } label: {
          HStack {
            Label(album.name, systemImage: album.type == "photo" ? "photo.on.rectangle" : "folder")
            Spacer()
            if moveTarget?.id == album.id { Image(systemName: "checkmark").foregroundStyle(Color.appGold) }
          }
        }
      }
      .navigationTitle("移動先を選ぶ")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("キャンセル") { isPickingTarget = false } }
      }
    }
    .presentationDetents([.medium, .large])
  }

  private func finish() {
    RemoteVideoListViewModel.invalidateAllMediaCache()
    onApplied()
    dismiss()
  }
}

// MARK: - カード

struct SwipeSortStamp: Equatable {
  enum Kind { case keep, trash, favorite, move }
  let kind: Kind
  let strength: CGFloat

  var label: String {
    switch kind {
    case .keep: return "残す"
    case .trash: return "ゴミ箱"
    case .favorite: return "お気に入り"
    case .move: return "移動"
    }
  }

  var color: Color {
    switch kind {
    case .keep: return Color(uiColor: .systemGreen)
    case .trash: return ArkTheme.negative
    case .favorite: return Color.appGold
    case .move: return ArkTheme.accent
    }
  }
}

private struct SwipeSortCardView: View {
  let card: SwipeSortCard
  let serverAddress: String
  let drag: CGSize
  let stamp: SwipeSortStamp?
  let preview: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      image
      info
      if let group = card.group { SwipeSortSiblingsRow(group: group, serverAddress: serverAddress) }
    }
    .padding(12)
    .background(Color.appDarkSurface, in: RoundedRectangle(cornerRadius: ArkTheme.radiusM))
    .overlay(alignment: .top) { stampView }
    .shadow(color: .black.opacity(0.35), radius: 12, y: 6)
  }

  private var image: some View {
    RemoteVideoThumbnailView(
      thumbnailURL: ServerAuth.mediaURL(
        address: serverAddress, path: "/thumbnail/\(card.id)", query: [URLQueryItem(name: "max", value: "1200")]
      ),
      duration: card.video.isPhoto ? 0 : card.video.duration,
      contentMode: .fit,
      forceSquare: false
    )
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .clipShape(RoundedRectangle(cornerRadius: ArkTheme.radiusS))
    .overlay(alignment: .bottomLeading) {
      if !card.video.isPhoto {
        Button(action: preview) {
          Label("再生して確かめる", systemImage: "play.fill")
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.black.opacity(0.6), in: Capsule())
            .foregroundStyle(.white)
        }
        .padding(8)
      }
    }
  }

  private var info: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(card.video.filename.cleanVideoTitle)
        .font(.headline)
        .lineLimit(2)
      HStack(spacing: 8) {
        if let group = card.group {
          Text("差分 \(group.position) / \(group.count) 本目")
        }
        Text(card.video.isPhoto ? "写真" : card.video.duration.mediaDurationText)
        if let size = card.video.fileSize {
          Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
      }
      .font(.caption.monospacedDigit())
      .foregroundStyle(Color.appTextSecondary)
    }
  }

  @ViewBuilder
  private var stampView: some View {
    if let stamp {
      Text(stamp.label)
        .font(.title2.weight(.heavy))
        .padding(.horizontal, 16).padding(.vertical, 6)
        .foregroundStyle(stamp.color)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(stamp.color, lineWidth: 3))
        .background(.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        .opacity(Double(stamp.strength))
        .padding(.top, 24)
        .accessibilityHidden(true)
    }
  }
}

/// 差分の束のほかの動画を小さく並べる（見比べるため）。
private struct SwipeSortSiblingsRow: View {
  let group: SwipeSortCard.Group
  let serverAddress: String

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text("同じ束のほかの \(group.siblingIDs.count) 本")
        .font(.caption2)
        .foregroundStyle(Color.appTextSecondary)
      ScrollView(.horizontal) {
        HStack(spacing: 6) {
          ForEach(group.siblingIDs, id: \.self) { id in
            RemoteVideoThumbnailView(
              thumbnailURL: ServerAuth.mediaURL(address: serverAddress, path: "/thumbnail/\(id)"),
              duration: 0
            )
            .frame(width: 72, height: 48)
            .clipShape(RoundedRectangle(cornerRadius: 4))
          }
        }
      }
      .scrollIndicators(.hidden)
    }
  }
}

private struct SwipeSortFinishedView: View {
  let count: Int
  let review: () -> Void

  var body: some View {
    VStack(spacing: 16) {
      Image(systemName: "checkmark.circle")
        .font(.system(size: 48))
        .foregroundStyle(Color.appGold)
      Text("\(count) 枚を決めました").font(.headline)
      Text("まだサーバーには何も送っていません．結果を確かめてから反映します．")
        .font(.subheadline)
        .foregroundStyle(Color.appTextSecondary)
        .multilineTextAlignment(.center)
      Button("結果を確かめて反映", action: review)
        .buttonStyle(.borderedProminent)
    }
    .padding()
  }
}

// MARK: - 下のボタン（スワイプしなくても同じことができる）

private struct SwipeSortActionBar: View {
  let allowsMove: Bool
  let canUndo: Bool
  let isFinished: Bool
  let perform: (SwipeSortDecision) -> Void
  let undo: () -> Void

  var body: some View {
    HStack(spacing: 0) {
      action("ゴミ箱", "trash", ArkTheme.negative) { perform(.trash) }
        .disabled(isFinished)
      action("1 枚戻す", "arrow.uturn.backward", Color.appTextSecondary, action: undo)
        .disabled(!canUndo)
      action("お気に入り", "heart.fill", Color.appGold) { perform(.favorite) }
        .disabled(isFinished)
      if allowsMove {
        action("移動", "folder.fill", ArkTheme.accent) { perform(.move(albumID: "")) }
          .disabled(isFinished)
      }
      action("残す", "checkmark", Color(uiColor: .systemGreen)) { perform(.keep) }
        .disabled(isFinished)
    }
  }

  private func action(_ title: String, _ icon: String, _ tint: Color, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      VStack(spacing: 4) {
        Image(systemName: icon).font(.title3.weight(.semibold))
        Text(title).font(.caption2)
      }
      .frame(maxWidth: .infinity, minHeight: ArkTheme.hitTarget)
    }
    .foregroundStyle(tint)
    .accessibilityLabel(title)
  }
}
