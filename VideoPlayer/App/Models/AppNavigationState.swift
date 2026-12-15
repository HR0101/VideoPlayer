import Foundation
import MediaServerKit

enum AppTab: Hashable { case home, album, offline, settings }

@MainActor
final class AppNavigationState: ObservableObject {
  @Published var selectedTab: AppTab = .home
  @Published var isShowingRemote = false
  @Published var isShowingShorts = false
  @Published var targetShortsVideo: RemoteVideoInfo?
  @Published var shortsJumpTrigger = UUID()
}
