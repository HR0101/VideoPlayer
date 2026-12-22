import SwiftUI

/// スマートアルバムを作る・直すシート（HR0101/ArkServer#121）。
/// 名前と条件を決めて保存すると，`/sync` を通して Mac・ほかの端末にも同じアルバムが出る。
struct SmartAlbumEditorSheet: View {
  /// 直すときは元の定義。新しく作るときは nil。
  let initialRule: SmartAlbumRule?
  let onSave: (SmartAlbumRule) -> Void

  @Environment(\.dismiss) private var dismiss
  @ObservedObject private var metadata = MediaMetadataManager.shared

  /// 並べ替え・削除で行がずれないよう，条件ごとに ID を持たせる。
  private struct ConditionRow: Identifiable, Equatable {
    let id = UUID()
    var condition: SmartAlbumCondition
  }

  @State private var name: String
  @State private var matchMode: SmartAlbumMatchMode
  @State private var rows: [ConditionRow]

  init(initialRule: SmartAlbumRule?, onSave: @escaping (SmartAlbumRule) -> Void) {
    self.initialRule = initialRule
    self.onSave = onSave
    let draft = initialRule.map(SmartAlbumDraft.init(rule:)) ?? SmartAlbumDraft()
    _name = State(initialValue: draft.name)
    _matchMode = State(initialValue: draft.matchMode)
    _rows = State(initialValue: draft.conditions.map { ConditionRow(condition: $0) })
  }

  private var draft: SmartAlbumDraft {
    var value = SmartAlbumDraft()
    value.name = name
    value.matchMode = matchMode
    value.conditions = rows.map(\.condition)
    return value
  }

  var body: some View {
    NavigationStack {
      Form {
        Section("名前") {
          TextField("例：お気に入りのライブ", text: $name)
        }

        Section("条件の組み合わせ") {
          Picker("条件の組み合わせ", selection: $matchMode) {
            ForEach(SmartAlbumMatchMode.allCases, id: \.self) { mode in
              Text(mode.displayName).tag(mode)
            }
          }
          .pickerStyle(.segmented)
          .labelsHidden()
        }

        Section {
          ForEach($rows) { $row in
            conditionEditor($row.condition)
          }
          .onDelete { rows.remove(atOffsets: $0) }

          Button {
            Haptics.light()
            rows.append(ConditionRow(condition: SmartAlbumConditionKind.tagContains.defaultCondition))
          } label: {
            Label("条件を追加", systemImage: "plus.circle")
          }
        } header: {
          Text("条件")
        } footer: {
          if let message = draft.validationMessage {
            Text(message).foregroundStyle(Color.appCaution)
          } else {
            Text(draft.makeRule(id: initialRule?.id ?? UUID()).summary)
          }
        }
      }
      .scrollContentBackground(.hidden)
      .background(AppBackground())
      .navigationTitle(initialRule == nil ? "スマートアルバムを作成" : "スマートアルバムを編集")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("キャンセル") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button(initialRule == nil ? "作成" : "保存") {
            Haptics.light()
            onSave(draft.makeRule(id: initialRule?.id ?? UUID()))
            dismiss()
          }
          .font(.body.weight(.semibold))
          .disabled(draft.validationMessage != nil)
        }
      }
    }
  }

  // MARK: - 条件 1 行

  @ViewBuilder
  private func conditionEditor(_ condition: Binding<SmartAlbumCondition>) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Picker("種類", selection: Binding(
        get: { condition.wrappedValue.kind },
        set: { newKind in
          if newKind != condition.wrappedValue.kind {
            condition.wrappedValue = newKind.defaultCondition
          }
        }
      )) {
        ForEach(SmartAlbumConditionKind.allCases) { kind in
          Text(kind.displayName).tag(kind)
        }
      }
      .pickerStyle(.menu)

      valueEditor(condition)
    }
    .padding(.vertical, 2)
  }

  @ViewBuilder
  private func valueEditor(_ condition: Binding<SmartAlbumCondition>) -> some View {
    switch condition.wrappedValue {
    case .tagContains(let text):
      HStack {
        TextField("タグ名（一部でも可）", text: Binding(
          get: { text },
          set: { condition.wrappedValue = .tagContains($0) }
        ))
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        if !metadata.allTags.isEmpty {
          Menu {
            ForEach(metadata.allTags, id: \.self) { tag in
              Button(tag) { condition.wrappedValue = .tagContains(tag) }
            }
          } label: {
            Image(systemName: "tag")
              .frame(minWidth: AppTheme.hitTarget, minHeight: AppTheme.hitTarget)
          }
          .accessibilityLabel("使ったことのあるタグから選ぶ")
        }
      }
    case .minRating(let stars):
      Stepper(value: Binding(
        get: { stars },
        set: { condition.wrappedValue = .minRating(SmartAlbumEvaluator.clampRating($0)) }
      ), in: 0...5) {
        Text("★\(stars)以上")
      }
    case .maxRating(let stars):
      Stepper(value: Binding(
        get: { stars },
        set: { condition.wrappedValue = .maxRating(SmartAlbumEvaluator.clampRating($0)) }
      ), in: 0...5) {
        Text(stars == 0 ? "評価なしだけ" : "★\(stars)以下")
      }
    case .minDurationSeconds(let seconds):
      durationStepper(seconds: seconds, suffix: "以上") { condition.wrappedValue = .minDurationSeconds($0) }
    case .maxDurationSeconds(let seconds):
      durationStepper(seconds: seconds, suffix: "以下") { condition.wrappedValue = .maxDurationSeconds($0) }
    case .isFavorite(let on):
      Picker("お気に入り", selection: Binding(
        get: { on },
        set: { condition.wrappedValue = .isFavorite($0) }
      )) {
        Text("お気に入り").tag(true)
        Text("お気に入り以外").tag(false)
      }
      .pickerStyle(.segmented)
      .labelsHidden()
    case .mediaType(let type):
      Picker("種類", selection: Binding(
        get: { type },
        set: { condition.wrappedValue = .mediaType($0) }
      )) {
        Text("動画").tag(SmartAlbumMediaType.video)
        Text("画像").tag(SmartAlbumMediaType.photo)
      }
      .pickerStyle(.segmented)
      .labelsHidden()
    case .filenameContains(let text):
      TextField("ファイル名に含む文字", text: Binding(
        get: { text },
        set: { condition.wrappedValue = .filenameContains($0) }
      ))
      .textInputAutocapitalization(.never)
      .autocorrectionDisabled()
    }
  }

  /// 長さは 10 分までは 30 秒刻み，それより長いと 5 分刻みで増減する。
  private func durationStepper(seconds: Double, suffix: String, set: @escaping (Double) -> Void) -> some View {
    let step: Double = seconds < 600 ? 30 : 300
    return Stepper {
      Text("\(SmartAlbumCondition.minutesText(seconds))\(suffix)")
    } onIncrement: {
      set(min(24 * 60 * 60, seconds + step))
    } onDecrement: {
      set(max(0, seconds - (seconds <= 600 ? 30 : 300)))
    }
  }
}
