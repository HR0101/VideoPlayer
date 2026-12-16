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
