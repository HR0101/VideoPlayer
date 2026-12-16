import Foundation
import MediaServerKit
import Testing
@testable import VideoPlayer

/// スワイプで仕分ける（#132）。
@MainActor
struct SwipeSortTests {
  private func video(_ id: String) -> RemoteVideoInfo {
    RemoteVideoInfo(
      id: id, filename: "\(id).mp4", duration: 30,
      importDate: Date(timeIntervalSince1970: 1_700_000_000), creationDate: nil, mediaType: "video"
    )
  }

  /// 呼ばれた順を記録する反映の代わり。
  private final class Recorder {
    var calls: [String] = []
    var moveResult: Result<Bool, Error> = .success(true)
    var trashResult: Result<Bool, Error> = .success(true)

    func applier() -> SwipeSortApplier {
      SwipeSortApplier(
        favorite: { ids in self.calls.append("favorite:\(ids.joined(separator: ","))") },
        move: { ids, target in
          self.calls.append("move:\(target):\(ids.joined(separator: ","))")
          return try self.moveResult.get()
        },
        trash: { ids in
          self.calls.append("trash:\(ids.joined(separator: ","))")
          return try self.trashResult.get()
        }
      )
    }
  }

  @Test("決めた行き先を，お気に入り・移動先ごと・ゴミ箱にまとめる")
  func planGroupsDecisions() {
    var session = SwipeSortSession.album(["a", "b", "c", "d", "e", "a"].map(video))
    #expect(session.cards.map(\.id) == ["a", "b", "c", "d", "e"], "同じ ID は 1 枚にする")

    session.decide(.keep)
    session.decide(.trash)
    session.decide(.move(albumID: "x"))
    session.decide(.favorite)
    session.decide(.move(albumID: "x"))

    let plan = session.plan
    #expect(plan.keepCount == 1)
    #expect(plan.trashIDs == ["b"])
    #expect(plan.favoriteIDs == ["d"])
    #expect(plan.moves == [.init(albumID: "x", videoIDs: ["c", "e"])])
    #expect(session.isFinished)
  }

  @Test("戻すと 1 枚前に戻り，その決定は結果から消える")
  func undoRemovesLastDecision() {
    var session = SwipeSortSession.album(["a", "b"].map(video))
    #expect(session.undo() == nil, "何も決めていなければ戻せない")
    session.decide(.trash)
    session.decide(.trash)
    session.decide(.trash)
    #expect(session.decisions.count == 2, "最後まで決めたら，それ以上は積まない")

    let back = session.undo()
    #expect(back?.id == "b")
    #expect(session.current?.id == "b")
    #expect(session.plan.trashIDs == ["a"])
  }

  @Test("差分の束から作ると，束ごとに並び，見つからない動画や 2 本に満たない束は外す")
  func variantsSessionBuildsGroups() {
    let groups = [
      RemoteVariantGroup(id: "g1", duration: 30, videoIDs: ["a", "b", "missing"]),
      RemoteVariantGroup(id: "g2", duration: 30, videoIDs: ["c", "missing"]),
      RemoteVariantGroup(id: "g3", duration: 30, videoIDs: ["d", "a", "e"]),
    ]
    let session = SwipeSortSession.variants(groups, videos: ["a", "b", "c", "d", "e"].map(video))

    #expect(session.cards.map(\.id) == ["a", "b", "d", "e"], "a は最初の束でだけ出す")
    #expect(session.cards[0].group == .init(id: "g1", position: 1, count: 2, siblingIDs: ["b"]))
    #expect(session.cards[2].group?.id == "g3")
    #expect(session.cards[2].group?.count == 2)
  }

  @Test("束の全部をゴミ箱に入れるときは，結果で知らせる")
  func fullyTrashedGroupIsFlagged() {
    let groups = [
      RemoteVariantGroup(id: "g1", duration: 30, videoIDs: ["a", "b"]),
      RemoteVariantGroup(id: "g2", duration: 30, videoIDs: ["c", "d"]),
    ]
    var session = SwipeSortSession.variants(groups, videos: ["a", "b", "c", "d"].map(video))
    session.decide(.trash)
    session.decide(.trash)
    session.decide(.trash)
    session.decide(.keep)

    #expect(session.plan.fullyTrashedGroupIDs == ["g1"])
  }

  @Test("反映は お気に入り → 移動 → ゴミ箱 の順")
  func applyRunsInOrder() async {
    var session = SwipeSortSession.album(["a", "b", "c"].map(video))
    session.decide(.trash)
    session.decide(.move(albumID: "x"))
    session.decide(.favorite)
    let recorder = Recorder()

    let outcome = await recorder.applier().apply(session.plan)

    #expect(outcome == .done)
    #expect(recorder.calls == ["favorite:c", "move:x:b", "trash:a"])
  }

  @Test("削除に PIN が要るときは，ゴミ箱の分だけを残して止まる")
  func stepUpKeepsOnlyTrash() async {
    var session = SwipeSortSession.album(["a", "b", "c"].map(video))
    session.decide(.trash)
    session.decide(.move(albumID: "x"))
    session.decide(.favorite)
    let recorder = Recorder()
    recorder.trashResult = .failure(ServerAPI.AccessError.stepUp)

    let outcome = await recorder.applier().apply(session.plan)

    guard case let .needsStepUp(remaining) = outcome else {
      Issue.record("PIN を求めるはず: \(outcome)")
      return
    }
    #expect(remaining.trashIDs == ["a"])
    #expect(remaining.moves.isEmpty && remaining.favoriteIDs.isEmpty, "反映済みの分は残さない")

    recorder.trashResult = .success(true)
    recorder.calls = []
    #expect(await recorder.applier().apply(remaining) == .done)
    #expect(recorder.calls == ["trash:a"], "PIN のあとはゴミ箱の分だけを送る")
  }

  @Test("移動に失敗したら，その先は送らずに止まる")
  func moveFailureStops() async {
    var session = SwipeSortSession.album(["a", "b"].map(video))
    session.decide(.move(albumID: "x"))
    session.decide(.trash)
    let recorder = Recorder()
    recorder.moveResult = .success(false)

    let outcome = await recorder.applier().apply(session.plan)

    guard case let .failed(_, remaining) = outcome else {
      Issue.record("失敗するはず: \(outcome)")
      return
    }
    #expect(recorder.calls == ["move:x:a"], "ゴミ箱には進まない")
    #expect(remaining.moves.count == 1)
    #expect(remaining.trashIDs == ["b"])
  }

  @Test("残すだけなら，反映するものは無い")
  func keepOnlyIsEmpty() {
    var session = SwipeSortSession.album(["a"].map(video))
    session.decide(.keep)
    #expect(session.plan.isEmpty)
  }
}
