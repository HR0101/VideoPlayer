import SwiftUI

/// Mac リモコンの再生中の画面に置く，「手元で連携」への入口（HR0101/ArkServer#147・#152・#153）。
/// 「手元で聴く」中は，そのことを添える。つなぎ先が替わったら，前の Mac で聴いていた分をやめる。
struct CompanionEntryLink: View {
  let serverAddress: String?

  @ObservedObject private var whisper = WhisperSyncController.shared

  var body: some View {
    NavigationLink {
      CompanionView(serverAddress: serverAddress)
    } label: {
      HStack(spacing: 14) {
        Image(systemName: "iphone.radiowaves.left.and.right")
          .font(.title3)
          .foregroundStyle(Color.appGold)
          .frame(width: 32)
        VStack(alignment: .leading, spacing: 3) {
          Text("手元で連携")
            .font(.headline)
            .foregroundStyle(Color.appIcon)
          Text(whisper.isListening ? "手元で聴いています" : "字幕を手元で読む・A-B ループ・手元で聴く・リアクション")
            .font(.caption)
            .foregroundStyle(whisper.isListening ? Color.appGold : Color.appTextSecondary)
            .multilineTextAlignment(.leading)
        }
        Spacer(minLength: 8)
        Image(systemName: "chevron.right")
          .font(.footnote.weight(.semibold))
          .foregroundStyle(Color.appTextSecondary)
      }
      .padding(16)
      .glassCard(cornerRadius: AppTheme.radiusM)
    }
    .buttonStyle(.plain)
    .onChange(of: serverAddress) { _, address in
      whisper.serverAddressChanged(to: address)
    }
  }
}

/// 手元の端末との連携の画面。Mac で再生中の動画について，次のことができる。
/// - 字幕を手元で読む（#147）：Mac で表示中の外部字幕を一覧にし，いまの行を追う。行をタップするとその区間を Mac でくり返す。
/// - A-B ループ：今の位置を A・B にしてくり返す，やめる。
/// - 手元で聴く（#152）：Mac を消音にして，手元のイヤホンで聴く。
/// - リアクション（#153）：決められた絵文字を Mac の画面に送る。届いたものを見る。
struct CompanionView: View {
  let serverAddress: String?

  @EnvironmentObject private var remote: RemoteControlViewModel
  @StateObject private var viewModel = CompanionViewModel()
  @ObservedObject private var whisper = WhisperSyncController.shared
  @FocusState private var isEditingReaction: Bool

  private let emojiColumns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 4)

  var body: some View {
    ZStack {
      AppBackground()
      ScrollView {
        VStack(spacing: 20) {
          if let state = viewModel.state, !state.isAvailable {
            NoticeCard(
              icon: "display",
              title: "Macで再生中の動画はありません",
              message: "Macで動画を再生すると，ここで字幕を読んだり，手元で聴いたりできます．"
            )
          }
          feedbackView
          lensSection
          loopSection
          whisperSection
          reactionSection
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 24)
      }
      .scrollDismissesKeyboard(.interactively)
    }
    .navigationTitle("手元で連携")
    .navigationBarTitleDisplayMode(.inline)
    .onAppear { viewModel.start(serverAddress: serverAddress) }
    .onDisappear { viewModel.stop() }
    .onChange(of: serverAddress) { _, address in
      viewModel.start(serverAddress: address)
      whisper.serverAddressChanged(to: address)
    }
  }

  // MARK: - お知らせ

  @ViewBuilder
  private var feedbackView: some View {
    if let errorMessage = viewModel.errorMessage {
      NoticeBanner(message: errorMessage, tone: .caution, actionTitle: "閉じる") {
        viewModel.clearError()
      }
    } else if let notice = viewModel.notice {
      NoticeBanner(message: notice, tone: .neutral, actionTitle: "閉じる") {
        viewModel.clearNotice()
      }
    }
  }

  // MARK: - 字幕を手元で読む（#147）

  private var lensSection: some View {
    VStack(alignment: .leading, spacing: 12) {
      sectionHeader("字幕を手元で読む", icon: "captions.bubble")

      Toggle(isOn: Binding(
        get: { viewModel.state?.isSubtitleOverlayHidden ?? false },
        set: { hidden in Task { await viewModel.setMacSubtitleHidden(hidden) } }
      )) {
        Text("Macの画面の字幕を隠す")
          .font(.subheadline)
      }
      .tint(Color.appGold)
      .disabled(viewModel.state?.isAvailable != true || viewModel.isSending)

      lensStatus

      if !viewModel.cues.isEmpty {
        cueList
      }
    }
    .padding(16)
    .glassCard(cornerRadius: AppTheme.radiusM)
  }

  @ViewBuilder
  private var lensStatus: some View {
    let text: String? = {
      guard viewModel.state?.isAvailable == true else { return nil }
      if !viewModel.hasLoadedSubtitles { return "字幕を読み込んでいます…" }
      if viewModel.cues.isEmpty { return "この動画には，Macで表示中の字幕ファイル（.srt / .vtt）がありません．" }
      return (viewModel.isBilingual ? "対訳つき・" : "") + "\(viewModel.cues.count) 行．タップするとMacでその区間をくり返します．"
    }()
    if let text {
      Text(text)
        .font(.caption)
        .foregroundStyle(Color.appTextSecondary)
    }
  }

  private var cueList: some View {
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(spacing: 6) {
          ForEach(Array(viewModel.cues.enumerated()), id: \.element.id) { offset, cue in
            cueRow(cue, isActive: offset == viewModel.activeCueIndex)
              .id(cue.id)
          }
        }
        .padding(.vertical, 4)
      }
      .frame(height: 320)
      .onChange(of: viewModel.activeCueIndex) { _, index in
        guard let index, viewModel.cues.indices.contains(index) else { return }
        withAnimation(.easeOut(duration: 0.2)) {
          proxy.scrollTo(viewModel.cues[index].id, anchor: .center)
        }
      }
    }
  }

  private func cueRow(_ cue: CompanionCue, isActive: Bool) -> some View {
    Button {
      Haptics.soft()
      Task { await viewModel.loop(cue) }
    } label: {
      HStack(alignment: .firstTextBaseline, spacing: 10) {
        Text(CompanionViewModel.clockText(cue.start))
          .font(.caption.monospacedDigit())
          .foregroundStyle(Color.appTextSecondary)
          .frame(minWidth: 40, alignment: .leading)
        VStack(alignment: .leading, spacing: 3) {
          Text(cue.primary)
            .font(.subheadline.weight(isActive ? .semibold : .regular))
            .foregroundStyle(isActive ? Color.appIcon : .primary)
          if let secondary = cue.secondary {
            Text(secondary)
              .font(.caption)
              .foregroundStyle(Color.appTextSecondary)
          }
        }
        .multilineTextAlignment(.leading)
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 8)
      .background(
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .fill(isActive ? Color.appGold.opacity(0.18) : Color.clear)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .stroke(isActive ? Color.appGold : Color.clear, lineWidth: 1)
      )
    }
    .buttonStyle(.plain)
    .disabled(viewModel.isSending)
    .accessibilityHint("Macでこの区間をくり返します")
  }

  // MARK: - A-B ループ

  private var loopSection: some View {
    VStack(alignment: .leading, spacing: 12) {
      sectionHeader("A-B ループ", icon: "repeat")

      HStack {
        Text("Macの再生位置")
          .font(.subheadline)
        Spacer()
        Text(CompanionViewModel.clockText(viewModel.macTime))
          .font(.subheadline.monospacedDigit().weight(.semibold))
          .foregroundStyle(Color.appIcon)
      }

      if let loop = viewModel.state?.abLoop {
        Label(
          "ループ中 \(CompanionViewModel.clockText(loop.lowerBound))〜\(CompanionViewModel.clockText(loop.upperBound))",
          systemImage: "repeat"
        )
        .font(.caption.weight(.semibold))
        .foregroundStyle(Color.appGold)
      } else if let markA = viewModel.markA {
        Text("A: \(CompanionViewModel.clockText(markA))．Bにする位置で「Bにしてループ」を押してください．")
          .font(.caption)
          .foregroundStyle(Color.appTextSecondary)
      }

      HStack(spacing: 10) {
        if viewModel.markA == nil {
          Button {
            Haptics.soft()
            viewModel.markAHere()
          } label: {
            Label("今の位置をAに", systemImage: "a.circle")
          }
          .buttonStyle(AppSecondaryButtonStyle(fullWidth: true))
        } else {
          Button {
            Haptics.soft()
            Task { await viewModel.setBHere() }
          } label: {
            Label("Bにしてループ", systemImage: "b.circle")
          }
          .buttonStyle(AppPrimaryButtonStyle(fullWidth: true))
          Button("Aを取り消す") { viewModel.cancelMarkA() }
            .buttonStyle(AppSecondaryButtonStyle(fullWidth: true))
        }
      }
      .disabled(viewModel.state?.isAvailable != true || viewModel.isSending)

      Button {
        Task { await viewModel.clearLoop() }
      } label: {
        Label("ループをやめる", systemImage: "xmark.circle")
      }
      .buttonStyle(AppSecondaryButtonStyle(fullWidth: true))
      .disabled(viewModel.state?.abLoop == nil || viewModel.isSending)
    }
    .padding(16)
    .glassCard(cornerRadius: AppTheme.radiusM)
  }

  // MARK: - 手元で聴く（#152）

  private var whisperSection: some View {
    VStack(alignment: .leading, spacing: 12) {
      sectionHeader("手元で聴く", icon: "earbuds")

      Text("Macを消音にして，同じ音をiPhoneで鳴らします．イヤホンで聴くと，部屋を静かにしたまま観られます．")
        .font(.caption)
        .foregroundStyle(Color.appTextSecondary)

      Button {
        Haptics.medium()
        if whisper.isListening {
          whisper.stop()
        } else if let serverAddress {
          Task { await whisper.start(serverAddress: serverAddress) }
        }
      } label: {
        Label(
          whisper.isListening ? "手元で聴くのをやめる" : "手元で聴く",
          systemImage: whisper.isListening ? "stop.circle" : "headphones"
        )
      }
      .buttonStyle(AppPrimaryButtonStyle(fullWidth: true))
      .disabled(whisper.isStarting || (!whisper.isListening && (serverAddress == nil || viewModel.state?.isAvailable != true)))

      if !whisper.statusMessage.isEmpty {
        HStack(spacing: 6) {
          Text(whisper.statusMessage)
          if let drift = whisper.driftMilliseconds {
            Text("・ずれ \(drift) ms")
              .monospacedDigit()
          }
        }
        .font(.caption)
        .foregroundStyle(whisper.isError ? Color.appCaution : Color.appTextSecondary)
      }

      VStack(alignment: .leading, spacing: 4) {
        HStack {
          Text("音のずれの補正")
            .font(.subheadline)
          Spacer()
          Text("\(whisper.offsetMilliseconds > 0 ? "+" : "")\(Int(whisper.offsetMilliseconds)) ms")
            .font(.subheadline.monospacedDigit())
            .foregroundStyle(Color.appTextSecondary)
        }
        Slider(
          value: $whisper.offsetMilliseconds,
          in: -WhisperSync.offsetLimitMilliseconds...WhisperSync.offsetLimitMilliseconds,
          step: 10
        )
        .tint(Color.appGold)
        Text("Bluetoothイヤホンで音が遅れるときは，＋の側へ動かすと早く鳴ります．")
          .font(.caption2)
          .foregroundStyle(Color.appTextSecondary)
      }
    }
    .padding(16)
    .glassCard(cornerRadius: AppTheme.radiusM)
  }

  // MARK: - リアクション（#153）

  private var reactionSection: some View {
    VStack(alignment: .leading, spacing: 12) {
      sectionHeader("リアクションをMacの画面に送る", icon: "face.smiling")

      LazyVGrid(columns: emojiColumns, spacing: 8) {
        ForEach(CompanionReactionRequest.allowedEmoji, id: \.self) { emoji in
          Button {
            Haptics.soft()
            isEditingReaction = false
            Task { await viewModel.sendReaction(emoji) }
          } label: {
            Text(emoji)
              .font(.system(size: 30))
              .frame(maxWidth: .infinity, minHeight: 52)
              .background(Color.appControl, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
          }
          .buttonStyle(.plain)
          .accessibilityLabel("\(emoji)を送る")
        }
      }
      .disabled(viewModel.state?.isAvailable != true)

      TextField("ひとこと（任意・\(CompanionReactionRequest.maxMessageLength)文字まで）", text: $viewModel.reactionMessage)
        .textFieldStyle(.roundedBorder)
        .focused($isEditingReaction)
      TextField("名前（任意）", text: $viewModel.reactionAuthor)
        .textFieldStyle(.roundedBorder)
        .textInputAutocapitalization(.never)
        .focused($isEditingReaction)

      if !viewModel.reactions.isEmpty {
        Divider()
        Text("この動画に届いたリアクション（タップでその位置へ）")
          .font(.caption.weight(.semibold))
          .foregroundStyle(Color.appTextSecondary)
        ForEach(viewModel.reactions.suffix(50).reversed()) { note in
          Button {
            Task { await remote.send(action: .seekTo, value: note.timestampSeconds) }
          } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
              Text(note.emoji)
              Text(CompanionViewModel.clockText(note.timestampSeconds))
                .font(.caption.monospacedDigit())
                .foregroundStyle(Color.appTextSecondary)
              VStack(alignment: .leading, spacing: 2) {
                if !note.author.isEmpty {
                  Text(note.author)
                    .font(.caption.weight(.semibold))
                }
                if !note.message.isEmpty {
                  Text(note.message)
                    .font(.caption)
                }
              }
              .multilineTextAlignment(.leading)
              Spacer(minLength: 0)
            }
          }
          .buttonStyle(.plain)
        }
      }
    }
    .padding(16)
    .glassCard(cornerRadius: AppTheme.radiusM)
  }

  private func sectionHeader(_ title: String, icon: String) -> some View {
    Label(title, systemImage: icon)
      .font(.headline)
      .foregroundStyle(Color.appIcon)
  }
}
