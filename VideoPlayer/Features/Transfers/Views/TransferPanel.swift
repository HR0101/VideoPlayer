import SwiftUI

// MARK: - 画面の下に出す進み具合

/// 送り受けの全体の進み具合。画面をふさがず，下に小さく出す。押すと 1 件ずつの一覧を開く。
struct TransferPanel: View {
  @ObservedObject var center: TransferCenter
  @State private var isShowingList = false
  /// 全部終わった直後だけ「完了」を出す。
  @State private var showsDone = false

  var body: some View {
    let summary = center.summary
    Group {
      if !summary.isIdle || summary.failed > 0 || showsDone {
        Button { isShowingList = true } label: { content(summary) }
          .buttonStyle(.plain)
          .accessibilityHint("押すと，1件ずつの進み具合を開きます")
          .transition(.move(edge: .bottom).combined(with: .opacity))
      }
    }
    .arkAnimation(ArkMotion.smooth, value: summary.isIdle)
    .onChange(of: summary.isIdle) { _, idle in
      guard idle, summary.finished > 0 else { return }
      showsDone = true
      Task {
        try? await Task.sleep(nanoseconds: 4_000_000_000)
        showsDone = false
      }
    }
    .sheet(isPresented: $isShowingList) {
      TransferListView(center: center)
        .presentationDetents([.medium, .large])
    }
  }

  private func content(_ summary: TransferSummary) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 10) {
        Image(systemName: icon(summary))
          .font(.title3)
          .foregroundStyle(summary.failed > 0 && summary.isIdle ? Color.appCaution : Color.appGold)
          .symbolEffect(.pulse, options: .repeating, isActive: !summary.isIdle)
        VStack(alignment: .leading, spacing: 2) {
          Text(TransferText.title(summary))
            .font(.subheadline.weight(.semibold))
          if let current = summary.current, !summary.isIdle {
            Text(current.filename)
              .font(.caption)
              .foregroundStyle(Color.appTextSecondary)
              .lineLimit(1)
          }
        }
        Spacer(minLength: 8)
        if !summary.isIdle {
          Text("\(Int(summary.fraction * 100))%")
            .font(.subheadline.weight(.bold).monospacedDigit())
        } else if summary.failed > 0 {
          Text("やり直す").font(.caption.weight(.semibold)).foregroundStyle(Color.appGold)
        }
      }
      if !summary.isIdle {
        ProgressView(value: summary.fraction)
          .progressViewStyle(.linear)
          .tint(Color.appGold)
        Text(TransferText.detail(summary, remaining: center.remainingSeconds))
          .font(.caption2.monospacedDigit())
          .foregroundStyle(Color.appTextSecondary)
      }
    }
    .padding(14)
    .glassCard(cornerRadius: AppTheme.radiusM)
    .padding(.horizontal)
    .accessibilityElement(children: .combine)
  }

  private func icon(_ summary: TransferSummary) -> String {
    if summary.isIdle { return summary.failed > 0 ? "exclamationmark.triangle.fill" : "checkmark.circle.fill" }
    if summary.uploads > 0 && summary.downloads == 0 { return "arrow.up.circle.fill" }
    if summary.downloads > 0 && summary.uploads == 0 { return "arrow.down.circle.fill" }
    return "arrow.up.arrow.down.circle.fill"
  }
}

/// 進み具合の文。
enum TransferText {
  static func title(_ summary: TransferSummary) -> String {
    if summary.isIdle {
      return summary.failed > 0 ? "\(summary.failed) 件が失敗しました" : "\(summary.finished) 件が終わりました"
    }
    let total = summary.active + summary.finished
    let done = summary.finished
    if summary.uploads > 0 && summary.downloads == 0 { return "Macへ送っています（\(done)/\(total)）" }
    if summary.downloads > 0 && summary.uploads == 0 { return "Macから保存しています（\(done)/\(total)）" }
    return "送り受けしています（\(done)/\(total)）"
  }

  static func detail(_ summary: TransferSummary, remaining: Double?) -> String {
    var parts: [String] = []
    if summary.bytesTotal > 0 {
      parts.append("\(bytes(summary.bytesDone)) / \(bytes(summary.bytesTotal))")
    }
    if let remaining { parts.append("残り\(duration(remaining))") }
    parts.append("アプリを閉じても続きます")
    return parts.joined(separator: " · ")
  }

  static func bytes(_ value: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
  }

  static func duration(_ seconds: Double) -> String {
    if seconds < 60 { return "約\(max(1, Int(seconds.rounded())))秒" }
    if seconds < 3600 { return "約\(Int((seconds / 60).rounded()))分" }
    let hours = Int(seconds / 3600)
    let minutes = Int((seconds - Double(hours) * 3600) / 60)
    return minutes == 0 ? "約\(hours)時間" : "約\(hours)時間\(minutes)分"
  }

  static func state(_ job: TransferJob) -> String {
    switch job.state {
    case .waiting: return "順番待ち"
    case .running:
      if job.bytesTotal > 0 { return "\(bytes(job.bytesDone)) / \(bytes(job.bytesTotal))" }
      return job.kind == .upload ? "送っています" : "受け取っています"
    case .saving: return job.destination == .app ? "このアプリへ保存しています" : "写真アプリへ保存しています"
    case .finished:
      if job.kind == .upload { return "送りました" }
      return job.destination == .app ? "このアプリに保存しました（オフライン → Macから保存）" : "写真アプリに保存しました"
    case .failed(let message): return message
    case .cancelled: return "取り消しました"
    }
  }
}

// MARK: - 1 件ずつの一覧

struct TransferListView: View {
  @ObservedObject var center: TransferCenter
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      List {
        if center.jobs.isEmpty {
          Text("送り受けしているものはありません")
            .foregroundStyle(Color.appTextSecondary)
        }
        ForEach(center.jobs.reversed()) { job in
          TransferRow(job: job, cancel: { center.cancel(job.id) }, retry: { center.retry(job.id) })
        }
        Section {
          EmptyView()
        } footer: {
          Text("アプリを裏に回したり，画面を消したりしても続きます．アプリの切り替え画面で上へはらって終了すると，iOS が送り受けを止めます（そのときは「やり直す」で続けられます）．")
        }
      }
      .navigationTitle("送り受け")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { toolbar }
    }
  }

  @ToolbarContentBuilder
  private var toolbar: some ToolbarContent {
    ToolbarItem(placement: .cancellationAction) {
      Button("閉じる") { dismiss() }
    }
    ToolbarItem(placement: .primaryAction) {
      Menu {
        Button("失敗したものをやり直す", systemImage: "arrow.clockwise") { center.retryAllFailed() }
          .disabled(center.summary.failed == 0)
        Button("終わったものを消す", systemImage: "checkmark.circle") { center.clearFinished() }
          .disabled(!center.jobs.contains { !$0.state.isActive })
        Button("すべて取り消す", systemImage: "xmark.circle", role: .destructive) { center.cancelAll() }
          .disabled(center.summary.isIdle)
      } label: {
        Image(systemName: "ellipsis.circle")
      }
      .accessibilityLabel("その他の操作")
    }
  }
}

private struct TransferRow: View {
  let job: TransferJob
  let cancel: () -> Void
  let retry: () -> Void

  private var isFailed: Bool {
    if case .failed = job.state { return true }
    return false
  }

  var body: some View {
    HStack(spacing: 12) {
      Image(systemName: job.kind == .upload ? "arrow.up.circle" : "arrow.down.circle")
        .font(.title3)
        .foregroundStyle(isFailed ? Color.appCaution : Color.appGold)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        Text(job.filename).font(.subheadline).lineLimit(1)
        if job.state.isActive {
          if let fraction = job.fraction {
            ProgressView(value: fraction).progressViewStyle(.linear).tint(Color.appGold)
          } else {
            ProgressView().progressViewStyle(.linear).tint(Color.appGold)
          }
        }
        Text(TransferText.state(job))
          .font(.caption)
          .foregroundStyle(isFailed ? Color.appCaution : Color.appTextSecondary)
          .lineLimit(2)
      }
      Spacer(minLength: 8)
      if job.state.isActive && job.state != .saving {
        Button(action: cancel) {
          Image(systemName: "xmark.circle.fill").font(.title3).foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("「\(job.filename)」を取り消す")
      } else if isFailed || job.state == .cancelled {
        Button("やり直す", action: retry)
          .buttonStyle(.borderless)
          .font(.caption.weight(.semibold))
      }
    }
    .accessibilityElement(children: .contain)
  }
}

// MARK: - アップロードが終わったら一覧を読み直す

extension View {
  /// このアルバムへのアップロードが終わるたびに `reload` を呼ぶ（送るのは裏で続くので，終わったときに一覧へ出す）。
  func reloadAfterUploads(to albumID: String, center: TransferCenter, reload: @escaping () -> Void) -> some View {
    modifier(ReloadAfterUploads(albumID: albumID, center: center, reload: reload))
  }
}

private struct ReloadAfterUploads: ViewModifier {
  let albumID: String
  @ObservedObject var center: TransferCenter
  let reload: () -> Void

  func body(content: Content) -> some View {
    content.onChange(of: center.uploadRevisions[albumID] ?? 0) { _, _ in reload() }
  }
}
