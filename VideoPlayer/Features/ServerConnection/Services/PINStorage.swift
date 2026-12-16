import Foundation
import Security

/// サーバーの PIN の保管場所（#9）。
/// 鍵は `ServerAuth.key(for:)`（scheme・host・port をそろえた形）なので，同じ Mac でもポートが違えば別に持つ。
protocol PINStorage: Sendable {
  func read(_ account: String) -> String?
  func write(_ pin: String, account: String)
  func delete(_ account: String)
}

/// キーチェーンに置く。この端末だけで使い，バックアップや別の端末へは移らない（最初のロック解除のあとから読める）。
struct KeychainPINStorage: PINStorage {
  var service = "com.HR.VideoPlayer.serverPIN"

  private func query(_ account: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
  }

  func read(_ account: String) -> String? {
    var request = query(account)
    request[kSecReturnData as String] = true
    request[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: AnyObject?
    guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
          let data = result as? Data else { return nil }
    return String(data: data, encoding: .utf8)
  }

  func write(_ pin: String, account: String) {
    let data = Data(pin.utf8)
    let attributes: [String: Any] = [
      kSecValueData as String: data,
      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
    ]
    let status = SecItemUpdate(query(account) as CFDictionary, attributes as CFDictionary)
    if status == errSecItemNotFound {
      SecItemAdd(query(account).merging(attributes) { _, new in new } as CFDictionary, nil)
    }
  }

  func delete(_ account: String) {
    SecItemDelete(query(account) as CFDictionary)
  }
}

extension KeychainPINStorage {
  /// キーチェーンを使えるか（署名なしで組んだテスト用のアプリでは使えない）。
  static func isAvailable(service: String = "com.HR.VideoPlayer.serverPIN.probe") -> Bool {
    let storage = KeychainPINStorage(service: service)
    let account = "probe"
    storage.write("1", account: account)
    defer { storage.delete(account) }
    return storage.read(account) == "1"
  }
}

/// アプリを動かしている間だけ覚えておく保管場所。
/// キーチェーンを使えないとき（署名なしのテスト用のアプリ）に使う。平文のまま端末に残さないため，
/// `UserDefaults` には戻さない。
final class MemoryPINStorage: PINStorage, @unchecked Sendable {
  private let lock = NSLock()
  private var values: [String: String] = [:]

  func read(_ account: String) -> String? { lock.withLock { values[account] } }
  func write(_ pin: String, account: String) { lock.withLock { values[account] = pin } }
  func delete(_ account: String) { lock.withLock { values[account] = nil } }
}

/// 以前は PIN を `UserDefaults` の `serverPIN_*` に平文で置いていた。キーチェーンへ移し，元の値は消す。
enum LegacyPINMigration {
  static let prefix = "serverPIN_"

  /// 移した件数を返す。キーチェーンにすでに値があれば，そちらを残す（新しく入れた PIN を古い値で上書きしない）。
  /// 読めない形の鍵（接続先を復元できないもの）は，使い道がないので移さずに消す。
  @discardableResult
  static func run(defaults: UserDefaults, storage: PINStorage) -> Int {
    var moved = 0
    for (key, value) in defaults.dictionaryRepresentation() where key.hasPrefix(prefix) {
      defer { defaults.removeObject(forKey: key) }
      guard let pin = value as? String, !pin.isEmpty else { continue }
      let address = String(key.dropFirst(prefix.count))
      guard ServerAuth.ServerOrigin(address: address) != nil else { continue }
      let account = ServerAuth.key(for: address)
      if storage.read(account) == nil {
        storage.write(pin, account: account)
        moved += 1
      }
    }
    return moved
  }
}
