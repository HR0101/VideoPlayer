import SwiftUI
import MediaServerKit

// MARK: - 星の数を選ぶ部品（HR0101/ArkServer#121）

/// ★を 5 つ並べ，押した数を選ぶ。いま選んでいる星をもう一度押すと 0（評価なし）に戻す。
struct StarRatingControl: View {
  @Binding var rating: Int
  var size: CGFloat = 26

  var body: some View {
    HStack(spacing: 6) {
      ForEach(1...5, id: \.self) { star in
        Button {
          Haptics.light()
          rating = rating == star ? 0 : star
        } label: {
          Image(systemName: star <= rating ? "star.fill" : "star")
            .font(.system(size: size))
            .foregroundStyle(star <= rating ? Color.yellow : Color.appTextTertiary)
            .frame(minWidth: AppTheme.hitTarget, minHeight: AppTheme.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
      }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("星の数")
    .accessibilityValue(rating == 0 ? "評価なし" : "\(rating)")
    .accessibilityAdjustableAction { direction in
      switch direction {
      case .increment: rating = min(5, rating + 1)
      case .decrement: rating = max(0, rating - 1)
      @unknown default: break
      }
    }
  }
}

// MARK: - 一覧に出す小さな印

/// 星とタグを 1 行で短く出す（「★4 · #ライブ #4K」）。どちらも無ければ何も出さない。
struct MediaMetadataLine: View {
  let videoID: String
  @ObservedObject private var metadata = MediaMetadataManager.shared

  init(videoID: String) {
    self.videoID = videoID
  }

  var body: some View {
    let rating = metadata.rating(for: videoID)
    let tags = metadata.tags(for: videoID)
    if rating > 0 || !tags.isEmpty {
      HStack(spacing: 6) {
        if rating > 0 {
          Label("\(rating)", systemImage: "star.fill")
            .labelStyle(.titleAndIcon)
            .foregroundStyle(Color.yellow)
            .accessibilityLabel("星\(rating)")
        }
        if !tags.isEmpty {
          Text(tags.map { "#\($0)" }.joined(separator: " "))
            .foregroundStyle(Color.appTextSecondary)
            .lineLimit(1)
        }
      }
      .font(.caption2.weight(.medium))
    }
  }
}

/// グリッドのサムネイルに重ねる星の印。星が無ければ何も出さない。
struct MediaRatingBadge: View {
  let videoID: String
  @ObservedObject private var metadata = MediaMetadataManager.shared

  init(videoID: String) {
    self.videoID = videoID
  }

  var body: some View {
    let rating = metadata.rating(for: videoID)
    if rating > 0 {
      HStack(spacing: 2) {
        Image(systemName: "star.fill").foregroundStyle(Color.yellow)
        Text("\(rating)").foregroundStyle(Color.white)
      }
      .font(.caption2.weight(.semibold).monospacedDigit())
      .padding(.horizontal, 6)
      .padding(.vertical, 3)
      .background(Color.black.opacity(0.55), in: Capsule())
      .accessibilityLabel("星\(rating)")
    }
  }
}

// MARK: - タグと星の編集（HR0101/ArkServer#121）

/// 1 つのメディアのタグと星を編集する。変更はその場で `/sync` へ流れ，Mac・ほかの端末とも共有される。
/// 「詳細情報」の中からは画面送りで，一覧のメニューからはシート（`MediaTagEditorSheet`）で開く。
struct MediaTagEditorView: View {
  let video: RemoteVideoInfo
  @ObservedObject private var metadata = MediaMetadataManager.shared
  @State private var newTag = ""
  @FocusState private var isTagFieldFocused: Bool

  init(video: RemoteVideoInfo) {
    self.video = video
  }

  private var currentTags: [String] { metadata.tags(for: video.id) }

  /// 入力中の文字に合う，まだ付けていない使用済みのタグ。
  private var suggestions: [String] {
    let query = SmartAlbumEvaluator.normalizeTag(newTag)
    return metadata.allTags
      .filter { tag in !currentTags.contains { $0.localizedCaseInsensitiveCompare(tag) == .orderedSame } }
      .filter { tag in query.map { tag.localizedStandardContains($0) } ?? true }
      .prefix(12)
      .map { $0 }
  }

  private var ratingBinding: Binding<Int> {
    Binding(
      get: { metadata.rating(for: video.id) },
      set: { metadata.setRating($0, for: video.id) }
    )
  }

  var body: some View {
    Form {
      Section {
        HStack {
          Spacer()
          StarRatingControl(rating: ratingBinding)
          Spacer()
        }
      } header: {
        Text("星")
      } footer: {
        Text("同じ星をもう一度押すと，評価なしに戻ります。")
      }

      Section("タグ") {
        if currentTags.isEmpty {
          Text("タグはまだありません")
            .foregroundStyle(Color.appTextSecondary)
        }
        ForEach(currentTags, id: \.self) { tag in
          HStack {
            Text("#\(tag)")
            Spacer()
            Button {
              Haptics.light()
              metadata.removeTag(tag, from: video.id)
            } label: {
              Image(systemName: "xmark.circle.fill")
                .foregroundStyle(Color.appTextTertiary)
                .frame(minWidth: AppTheme.hitTarget, minHeight: AppTheme.hitTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("タグ「\(tag)」を外す")
          }
        }
        HStack {
          TextField("タグを追加", text: $newTag)
            .focused($isTagFieldFocused)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.done)
            .onSubmit(addNewTag)
          Button("追加", action: addNewTag)
            .disabled(SmartAlbumEvaluator.normalizeTag(newTag) == nil)
        }
      }

      if !suggestions.isEmpty {
        Section("使ったことのあるタグ") {
          ForEach(suggestions, id: \.self) { tag in
            Button {
              Haptics.light()
              metadata.addTag(tag, to: video.id)
            } label: {
              Label("#\(tag)", systemImage: "plus.circle")
            }
          }
        }
      }
    }
    .scrollContentBackground(.hidden)
    .background(AppBackground())
    .navigationTitle("タグと星")
    .navigationBarTitleDisplayMode(.inline)
  }

  private func addNewTag() {
    guard SmartAlbumEvaluator.normalizeTag(newTag) != nil else { return }
    Haptics.light()
    metadata.addTag(newTag, to: video.id)
    newTag = ""
    isTagFieldFocused = true
  }
}

/// 一覧のメニュー「タグと星」から開くシート。
struct MediaTagEditorSheet: View {
  let video: RemoteVideoInfo
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      MediaTagEditorView(video: video)
        .toolbar {
          ToolbarItem(placement: .confirmationAction) {
            Button("完了") { dismiss() }
              .font(.body.weight(.semibold))
          }
        }
    }
  }
}
