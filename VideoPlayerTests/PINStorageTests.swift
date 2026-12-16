import Foundation
import Testing
@testable import VideoPlayer

/// サーバーの PIN をキーチェーンに置き，接続先ごとに分ける（#9）。
@Suite(.serialized)
struct PINStorageTests {
  /// キーチェーンの代わり。
  private final class MemoryStorage: PINStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    func read(_ account: String) -> String? { lock.withLock { values[account] } }
    func write(_ pin: String, account: String) { lock.withLock { values[account] = pin } }
    func delete(_ account: String) { lock.withLock { values[account] = nil } }
    var all: [String: String] { lock.withLock { values } }
  }

  private func makeDefaults() -> UserDefaults {
    let name = "PINStorageTests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
  }

  @Test("同じホストでも，ポートが違えば別の鍵になる")
  func keysSeparatePorts() {
    #expect(ServerAuth.key(for: "http://mac.local:8080") != ServerAuth.key(for: "http://mac.local:9090"))
    #expect(ServerAuth.key(for: "http://Mac.local.:8080/") == ServerAuth.key(for: "http://mac.local:8080"),
            "大文字・末尾の点・末尾の / はそろえる")
    #expect(ServerAuth.key(for: "http://mac.local") == ServerAuth.key(for: "http://mac.local:80"))
  }

  @Test("以前の平文の PIN をキーチェーンへ移し，元の値は残さない")
  func legacyPINsMoveToTheKeychain() {
    let defaults = makeDefaults()
    let storage = MemoryStorage()
    defaults.set("111111", forKey: "serverPIN_http://mac.local:8080")
    defaults.set("222222", forKey: "serverPIN_http://mac.local.:9090")
    defaults.set("333333", forKey: "serverPIN_not a url")
    defaults.set("keep", forKey: "otherSetting")

    let moved = LegacyPINMigration.run(defaults: defaults, storage: storage)

    #expect(moved == 2)
    #expect(storage.read(ServerAuth.key(for: "http://mac.local:8080")) == "111111")
    #expect(storage.read(ServerAuth.key(for: "http://mac.local:9090")) == "222222", "末尾の点はそろえて移す")
    #expect(!defaults.dictionaryRepresentation().keys.contains { $0.hasPrefix("serverPIN_") }, "平文の値は残さない")
    #expect(defaults.string(forKey: "otherSetting") == "keep", "ほかの設定には触れない")
  }

  @Test("キーチェーンにすでにある PIN は，古い平文の値で上書きしない")
  func newerKeychainValueWins() {
    let defaults = makeDefaults()
    let storage = MemoryStorage()
    let account = ServerAuth.key(for: "http://mac.local:8080")
    storage.write("999999", account: account)
    defaults.set("111111", forKey: "serverPIN_http://mac.local:8080")

    LegacyPINMigration.run(defaults: defaults, storage: storage)

    #expect(storage.read(account) == "999999")
    #expect(defaults.string(forKey: "serverPIN_http://mac.local:8080") == nil)
  }

  @Test(
    "キーチェーンに保存・取得・上書き・削除できる",
    .enabled(if: KeychainPINStorage.isAvailable(), "署名なしで組んだテスト用のアプリではキーチェーンを使えない")
  )
  func keychainRoundTrip() {
    let storage = KeychainPINStorage(service: "com.HR.VideoPlayer.tests.\(UUID().uuidString)")
    let account = ServerAuth.key(for: "http://mac.local:8080")
    defer { storage.delete(account) }

    #expect(storage.read(account) == nil)
    storage.write("123456", account: account)
    #expect(storage.read(account) == "123456")
    storage.write("654321", account: account)
    #expect(storage.read(account) == "654321")
    storage.delete(account)
    #expect(storage.read(account) == nil)
  }

  @Test("ServerAuth を通して保存した PIN は，ポートの違う接続先と混ざらない")
  func serverAuthKeepsPortsApart() {
    let a = "http://pin-test.local:8080"
    let b = "http://pin-test.local:9090"
    defer { ServerAuth.clear(for: a); ServerAuth.clear(for: b) }

    ServerAuth.setPIN("111111", for: a)
    #expect(ServerAuth.pin(for: a) == "111111")
    #expect(ServerAuth.pin(for: b) == nil)
    ServerAuth.clear(for: a)
    #expect(ServerAuth.pin(for: a) == nil)
  }
}
