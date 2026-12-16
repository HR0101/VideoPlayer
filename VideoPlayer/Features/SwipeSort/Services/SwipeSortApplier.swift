import Foundation

/// 仕分けの結果を反映する（#132）。
///
/// お気に入り → 移動 → ゴミ箱 の順に反映する。ゴミ箱は削除系の保護で PIN を求められることがあるので最後にし，
/// 途中で止まったら，まだ反映していない分（`remaining`）を返す。PIN を入れ直したあと，その分だけをもう一度反映できる。
struct SwipeSortApplier {
  enum Outcome: Equatable {
    case done
    /// 削除に PIN が要る。`remaining` を PIN の入力のあとに反映し直す。
    case needsStepUp(remaining: SwipeSortPlan)
    /// 接続が切れたなど。`remaining` は反映していない分。
    case failed(message: String, remaining: SwipeSortPlan)
  }

  var favorite: @MainActor ([String]) -> Void
  var move: ([String], String) async throws -> Bool
  var trash: ([String]) async throws -> Bool

  @MainActor
  func apply(_ plan: SwipeSortPlan) async -> Outcome {
    var remaining = plan
    if !remaining.favoriteIDs.isEmpty {
      favorite(remaining.favoriteIDs)
      remaining.favoriteIDs = []
    }

    while let next = remaining.moves.first {
      do {
        guard try await move(next.videoIDs, next.albumID) else {
          return .failed(message: "アルバムへ移せませんでした．書き込み権限を確認してください．", remaining: remaining)
        }
      } catch {
        return .failed(message: "アルバムへ移せませんでした．接続を確認してください．", remaining: remaining)
      }
      remaining.moves.removeFirst()
    }

    if !remaining.trashIDs.isEmpty {
      do {
        guard try await trash(remaining.trashIDs) else {
          return .failed(message: "ゴミ箱に入れられませんでした．書き込み権限を確認してください．", remaining: remaining)
        }
      } catch ServerAPI.AccessError.stepUp {
        return .needsStepUp(remaining: remaining)
      } catch ServerAPI.AccessError.sessionExpired {
        return .failed(message: "接続が切れました．サーバーにつなぎ直してから，もう一度反映してください．", remaining: remaining)
      } catch {
        return .failed(message: "ゴミ箱に入れられませんでした．接続を確認してください．", remaining: remaining)
      }
      remaining.trashIDs = []
    }
    return .done
  }
}

extension SwipeSortApplier {
  /// サーバーへ実際に送る組み立て。`sourceAlbumID` は仕分けたアルバム（移動元・ゴミ箱に入れる元）。
  static func server(address: String, sourceAlbumID: String) -> SwipeSortApplier {
    SwipeSortApplier(
      favorite: { ids in
        let favorites = FavoritesManager.shared
        for id in ids where !favorites.isFavorite(id) { favorites.toggle(id) }
      },
      move: { ids, target in
        try await ServerAPI.moveVideos(
          serverAddress: address, videoIDs: ids, sourceAlbumID: sourceAlbumID, targetAlbumID: target
        )
      },
      trash: { ids in
        try await ServerAPI.deleteVideos(serverAddress: address, videoIDs: ids, albumID: sourceAlbumID)
      }
    )
  }
}
