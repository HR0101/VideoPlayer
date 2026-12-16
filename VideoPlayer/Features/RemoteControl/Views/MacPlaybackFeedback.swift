import SwiftUI

extension View {
  /// 「Macで再生」に失敗したとき，操作した画面に理由と「再試行」を出す（#10）。
  /// PIN が要るときは「PINを入力」から入力画面へ進める。
  func macPlaybackFeedback(
    _ controller: MacPlaybackController,
    retry: @escaping (MacPlaybackController.Failure) -> Void
  ) -> some View {
    modifier(MacPlaybackFeedback(controller: controller, retry: retry))
  }
}

private struct MacPlaybackFeedback: ViewModifier {
  @ObservedObject var controller: MacPlaybackController
  let retry: (MacPlaybackController.Failure) -> Void

  func body(content: Content) -> some View {
    content
      .alert(
        controller.failure?.reason.title ?? "",
        isPresented: Binding(
          get: { controller.failure != nil },
          set: { if !$0 { controller.failure = nil } }
        ),
        presenting: controller.failure
      ) { failure in
        if failure.reason == .authentication {
          Button("PINを入力") { controller.isShowingPINEntry = true }
        }
        Button("再試行") { retry(failure) }
        Button("閉じる", role: .cancel) { controller.failure = nil }
      } message: { failure in
        Text(failure.reason.message)
      }
      .sheet(isPresented: $controller.isShowingPINEntry) {
        PINAuthSheet(stepUp: false)
      }
  }
}
