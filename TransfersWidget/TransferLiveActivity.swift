import ActivityKit
import MediaServerKit
import SwiftUI
import WidgetKit

@main
struct TransfersWidgetBundle: WidgetBundle {
  var body: some Widget {
    TransferLiveActivity()
  }
}

/// 送り受けの進み具合を，Dynamic Island とロック画面に出す。
struct TransferLiveActivity: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: TransferActivityAttributes.self) { context in
      LockScreenTransferView(state: context.state)
        .padding(16)
        .activityBackgroundTint(Color.black.opacity(0.75))
        .activitySystemActionForegroundColor(.white)
    } dynamicIsland: { context in
      let state = context.state
      return DynamicIsland {
        DynamicIslandExpandedRegion(.leading) {
          Label {
            Text(state.percentText).font(.title3.weight(.bold).monospacedDigit())
          } icon: {
            TransferIcon(state: state)
          }
          .padding(.leading, 4)
        }
        DynamicIslandExpandedRegion(.trailing) {
          RemainingText(state: state)
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.trailing, 4)
        }
        DynamicIslandExpandedRegion(.bottom) {
          VStack(alignment: .leading, spacing: 6) {
            Text(state.title).font(.subheadline.weight(.semibold)).lineLimit(1)
            TransferBar(state: state)
            Text(state.detail).font(.caption2.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
          }
        }
      } compactLeading: {
        TransferIcon(state: state)
      } compactTrailing: {
        Text(state.isFinished ? "完了" : state.percentText)
          .font(.caption.weight(.semibold).monospacedDigit())
          .foregroundStyle(state.failedCount > 0 && state.isFinished ? .orange : .white)
      } minimal: {
        TransferRing(state: state)
      }
    }
  }
}

private struct TransferIcon: View {
  let state: TransferActivityAttributes.ContentState

  var body: some View {
    Image(systemName: icon)
      .foregroundStyle(state.isFinished && state.failedCount > 0 ? .orange : .yellow)
  }

  private var icon: String {
    if state.isFinished { return state.failedCount > 0 ? "exclamationmark.triangle.fill" : "checkmark.circle.fill" }
    return state.isUpload ? "arrow.up.circle.fill" : "arrow.down.circle.fill"
  }
}

/// バー。見積もった終わりの時刻が分かれば，アプリが止まっていても時間に合わせて進む。
private struct TransferBar: View {
  let state: TransferActivityAttributes.ContentState

  var body: some View {
    Group {
      if state.isFinished {
        ProgressView(value: 1)
      } else if let start = state.progressStart, let end = state.estimatedEnd, end > start {
        ProgressView(timerInterval: start...end, countsDown: false) { EmptyView() } currentValueLabel: { EmptyView() }
      } else {
        ProgressView(value: state.fraction)
      }
    }
    .progressViewStyle(.linear)
    .tint(.yellow)
  }
}

/// 小さな丸（Dynamic Island がほかのアプリと分け合っているとき）。
private struct TransferRing: View {
  let state: TransferActivityAttributes.ContentState

  var body: some View {
    Group {
      if state.isFinished {
        TransferIcon(state: state)
      } else if let start = state.progressStart, let end = state.estimatedEnd, end > start {
        ProgressView(timerInterval: start...end, countsDown: false) { EmptyView() } currentValueLabel: { EmptyView() }
          .progressViewStyle(.circular)
      } else {
        ProgressView(value: state.fraction).progressViewStyle(.circular)
      }
    }
    .tint(.yellow)
  }
}

/// 残り時間（分かれば，時間に合わせて減っていく）。
private struct RemainingText: View {
  let state: TransferActivityAttributes.ContentState

  var body: some View {
    if state.isFinished {
      Text(state.failedCount > 0 ? "失敗 \(state.failedCount) 件" : "完了")
    } else if let end = state.estimatedEnd, end > Date() {
      Text("残り ") + Text(timerInterval: Date()...end, countsDown: true)
    } else {
      Text("計算中")
    }
  }
}

private struct LockScreenTransferView: View {
  let state: TransferActivityAttributes.ContentState

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        TransferIcon(state: state)
        Text(state.title).font(.subheadline.weight(.semibold)).lineLimit(1)
        Spacer()
        Text(state.isFinished ? "完了" : state.percentText)
          .font(.subheadline.weight(.bold).monospacedDigit())
      }
      TransferBar(state: state)
      HStack {
        Text(state.detail).lineLimit(1)
        Spacer()
        RemainingText(state: state)
      }
      .font(.caption.monospacedDigit())
      .foregroundStyle(.secondary)
    }
    .foregroundStyle(.white)
  }
}
