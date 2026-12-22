import SwiftUI
import MediaServerKit
import Photos

// MARK: - Information Sheet
struct VideoInfoSheetView: View {
    let video: RemoteVideoInfo
    let serverAddress: String
    @Environment(\.dismiss) var dismiss
    var downloadManager: TransferCenter?
    @ObservedObject private var metadata = MediaMetadataManager.shared

    init(video: RemoteVideoInfo, serverAddress: String, downloadManager: TransferCenter? = nil) {
        self.video = video
        self.serverAddress = serverAddress
        self.downloadManager = downloadManager
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    RemoteVideoThumbnailView(
                        thumbnailURL: ServerAuth.mediaURL(address: serverAddress, path: "/thumbnail/\(video.id)"),
                        duration: video.duration
                    )
                    .aspectRatio(16/9, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: AppTheme.radiusM, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: AppTheme.radiusM, style: .continuous)
                            .strokeBorder(AppTheme.cardStroke, lineWidth: 0.5)
                    )

                    // 動画は，写真アプリか，このアプリの中かを選ぶ（写真はいつも写真アプリ）。
                    Button { startDownload(to: .photos) } label: {
                        Label("写真アプリに保存", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(AppPrimaryButtonStyle(fullWidth: true))
                    if !video.isPhoto && video.duration > 0 {
                        Button { startDownload(to: .app) } label: {
                            Label("このアプリに保存", systemImage: "iphone.and.arrow.forward")
                        }
                        .buttonStyle(AppPrimaryButtonStyle(fullWidth: true))
                    }

                    // 情報は平らなカードに、小さな見出しと値だけを並べる（色や半透明は使わない）。
                    VStack(alignment: .leading, spacing: 14) {
                        InfoRow(title: "ファイル名", value: video.filename, isMain: true)
                        separator
                        HStack(alignment: .top) {
                            if !video.isPhoto {
                                InfoRow(title: "長さ", value: formatDuration(video.duration))
                                Spacer()
                            }
                            InfoRow(title: "インポート日", value: video.importDate.formatted(date: .abbreviated, time: .omitted))
                            if !video.isPhoto { Spacer() }
                        }
                        if let creationDate = video.creationDate {
                            separator
                            InfoRow(title: "撮影日時", value: creationDate.formatted(date: .abbreviated, time: .omitted))
                        }
                        separator
                        InfoRow(title: "種類", value: video.isPhoto ? "画像" : "動画")
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .glassCard(cornerRadius: AppTheme.radiusM)

                    tagsAndRatingCard

                    Spacer(minLength: 24)
                }
                .padding(.horizontal, 20)
                .padding(.top, 20)
            }
            .background(AppBackground())
            .navigationTitle("詳細情報")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完了") { dismiss() }
                        .font(.body.weight(.semibold))
                }
            }
        }
    }

    /// 星とタグ（HR0101/ArkServer#121）。星はここで直接変えられ，タグは画面を送って編集する。
    private var tagsAndRatingCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("星")
                .font(.caption)
                .foregroundStyle(Color.appTextSecondary)
            StarRatingControl(rating: Binding(
                get: { metadata.rating(for: video.id) },
                set: { metadata.setRating($0, for: video.id) }
            ))
            separator
            NavigationLink {
                MediaTagEditorView(video: video)
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("タグ")
                            .font(.caption)
                            .foregroundStyle(Color.appTextSecondary)
                        let tags = metadata.tags(for: video.id)
                        Text(tags.isEmpty ? "タグを追加" : tags.map { "#\($0)" }.joined(separator: " "))
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(tags.isEmpty ? Color.appTextSecondary : Color.appIcon)
                            .multilineTextAlignment(.leading)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.appTextTertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(cornerRadius: AppTheme.radiusM)
    }

    private var separator: some View {
        Rectangle().fill(Color.appSeparator).frame(height: 0.5)
    }

    private func startDownload(to destination: TransferJob.Destination) {
        guard let url = ServerAuth.mediaURL(address: serverAddress, path: "/video/\(video.id)") else { return }
        downloadManager?.startDownload(
            url: url, serverAddress: serverAddress, filename: video.filename,
            isPhoto: video.isPhoto || video.duration == 0, destination: destination
        )
        dismiss()
    }

    private func formatDuration(_ totalSeconds: TimeInterval) -> String {
        let s = Int(totalSeconds)
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    private struct InfoRow: View {
        let title: String
        let value: String
        var isMain: Bool = false

        var body: some View {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(Color.appTextSecondary)
                Text(value)
                    .font(isMain ? .headline : .subheadline.weight(.medium))
                    .foregroundStyle(Color.appIcon)
            }
        }
    }
}

// MARK: - Shake Gesture Components
