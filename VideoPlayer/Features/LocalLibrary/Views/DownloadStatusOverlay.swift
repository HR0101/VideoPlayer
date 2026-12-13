import SwiftUI

struct DownloadStatusOverlay: View {
  @EnvironmentObject var downloadManager: DownloadManager

  var body: some View {
    VStack(spacing: 10) {
      if let errorMessage = downloadManager.errorMessage {
        errorView(message: errorMessage)
      }

      if let successMessage = downloadManager.successMessage {
        successView(message: successMessage)
      }

      if downloadManager.isDownloading {
        progressView
      }
    }
    .arkAnimation(
      ArkMotion.smooth,
      value: downloadManager.isDownloading
    )
  }

  private func errorView(message: String) -> some View {
    HStack(spacing: 12) {
      Image(systemName: "exclamationmark.triangle")
        .foregroundStyle(Color.appCaution)
      Text(message)
        .font(.caption.weight(.medium))
        .foregroundStyle(Color.appIcon)
        .lineLimit(2)
      Spacer()
      Button {
        withArkAnimation {
          downloadManager.errorMessage = nil
        }
      } label: {
        Image(systemName: "xmark")
          .font(.caption.weight(.bold))
          .foregroundStyle(.secondary).minimumTapTarget()
      }
    }
    .padding(14)
    .glassCard(cornerRadius: AppTheme.radiusM)
    .padding(.horizontal)
    .onAppear {
      DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
        withArkAnimation {
          downloadManager.errorMessage = nil
        }
      }
    }
  }

  private func successView(message: String) -> some View {
    HStack(spacing: 12) {
      Image(systemName: "checkmark.circle.fill")
        .foregroundStyle(Color.appOnline)
        .symbolEffect(.bounce, value: message)
      Text(message)
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.primary)
      Spacer()
    }
    .padding(14)
    .glassCard(cornerRadius: AppTheme.radiusM)
    .padding(.horizontal)
  }

  private var progressView: some View {
    HStack(spacing: 15) {
      VStack(alignment: .leading, spacing: 6) {
        HStack {
          Text("ダウンロード中…")
            .font(.caption.weight(.medium))
            .foregroundStyle(Color.appTextSecondary)
          Spacer()
          Text("\(Int(downloadManager.progress * 100))%")
            .font(.caption.weight(.bold).monospacedDigit())
            .foregroundStyle(Color.appIcon)
        }

        Text(downloadManager.currentFilename)
          .font(.subheadline.bold())
          .foregroundStyle(.primary)
          .lineLimit(1)

        ProgressView(value: downloadManager.progress)
          .progressViewStyle(.linear)
          .tint(Color.appGold)
      }

      Button {
        downloadManager.cancelDownload()
      } label: {
        Image(systemName: "xmark.circle.fill")
          .font(.title2)
          .foregroundStyle(.secondary).minimumTapTarget()
      }
    }
    .padding(14)
    .glassCard(cornerRadius: AppTheme.radiusM)
    .padding(.horizontal)
  }
}
