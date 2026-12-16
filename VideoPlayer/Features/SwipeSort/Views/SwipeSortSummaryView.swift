import MediaServerKit
import SwiftUI

/// 仕分けの結果を確かめて，まとめて反映する（#132）。
struct SwipeSortSummaryView: View {
  let session: SwipeSortSession
  let moveTargets: [RemoteAlbumInfo]
  let applier: SwipeSortApplier
  let onDone: () -> Void

  @Environment(\.dismiss) private var dismiss
  @State private var isApplying = false
  @State private var message: String?
  @State private var needsStepUp = false
  /// 途中まで反映したときの，まだ反映していない分。
  @State private var remaining: SwipeSortPlan?

  private var plan: SwipeSortPlan { remaining ?? session.plan }
  private var undecided: Int { session.cards.count - session.currentIndex }

  var body: some View {
    NavigationStack {
      List {
        Section { rows } footer: { footer }
        if !plan.fullyTrashedGroupIDs.isEmpty {
          Section {
            Label(
              "差分の束 \(plan.fullyTrashedGroupIDs.count) 個は，中の動画を全部ゴミ箱に入れます（1 本も残りません）．",
              systemImage: "exclamationmark.triangle.fill"
            )
            .foregroundStyle(ArkTheme.caution)
          }
        }
        if let message {
          Section { Text(message).foregroundStyle(ArkTheme.negative) }
        }
      }
      .navigationTitle("仕分けの結果")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { toolbar }
      .interactiveDismissDisabled(isApplying)
    }
    .sheet(isPresented: $needsStepUp) { PINAuthSheet(stepUp: true) }
  }

  @ViewBuilder
  private var rows: some View {
    if remaining == nil {
      row("残す", "checkmark", session.plan.keepCount)
    }
    row("お気に入りに追加", "heart.fill", plan.favoriteIDs.count)
    ForEach(plan.moves, id: \.albumID) { move in
      row("「\(albumName(move.albumID))」へ移す", "folder.fill", move.videoIDs.count)
    }
    row("ゴミ箱に入れる", "trash", plan.trashIDs.count)
  }

  private var footer: some View {
    VStack(alignment: .leading, spacing: 4) {
      if undecided > 0 { Text("まだ決めていない \(undecided) 枚は，そのまま残ります．") }
      if !plan.trashIDs.isEmpty { Text("ゴミ箱に入れたものは，Mac のアプリのゴミ箱から戻せます．") }
      if remaining != nil { Text("一部は反映済みです．残りを反映します．") }
    }
  }

  @ToolbarContentBuilder
  private var toolbar: some ToolbarContent {
    ToolbarItem(placement: .cancellationAction) {
      Button("戻る") { dismiss() }.disabled(isApplying)
    }
    ToolbarItem(placement: .confirmationAction) {
      if isApplying {
        ProgressView()
      } else {
        Button(plan.isEmpty ? "閉じる" : "反映する") { apply() }
          .fontWeight(.semibold)
      }
    }
  }

  private func row(_ title: String, _ icon: String, _ count: Int) -> some View {
    HStack {
      Label(title, systemImage: icon)
      Spacer()
      Text("\(count) 枚").monospacedDigit().foregroundStyle(Color.appTextSecondary)
    }
    .accessibilityElement(children: .combine)
  }

  private func albumName(_ id: String) -> String {
    moveTargets.first { $0.id == id }?.name ?? "アルバム"
  }

  private func apply() {
    guard !plan.isEmpty else { onDone(); return }
    isApplying = true
    message = nil
    let toApply = plan
    Task {
      let outcome = await applier.apply(toApply)
      isApplying = false
      switch outcome {
      case .done:
        Haptics.medium()
        onDone()
      case let .needsStepUp(rest):
        remaining = rest
        message = "ゴミ箱に入れるには PIN が要ります．PIN を入れたら，もう一度「反映する」を押してください．"
        needsStepUp = true
      case let .failed(text, rest):
        remaining = rest
        message = text
      }
    }
  }
}
