import Foundation
import Security

/// Keeps one small secret.
protocol SecretStore: Sendable {
  /// Nil when nothing is kept. Throws when that can't be known.
  func load() throws -> Data?
  func save(_ data: Data) throws
  func delete() throws
}

/// Keeps the secret in this device's Keychain: never synced to iCloud, never
/// restored to another device, and readable in the background once the watch
/// has been unlocked.
struct KeychainStore: SecretStore {
  struct Failure: Error, Equatable {
    let status: OSStatus
  }

  let service: String
  let account: String

  func load() throws -> Data? {
    var query = item
    query[kSecReturnData] = true
    query[kSecMatchLimit] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess else { throw Failure(status: status) }
    return result as? Data
  }

  func save(_ data: Data) throws {
    let attributes: [CFString: Any] = [
      kSecValueData: data,
      kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
    ]
    var status = SecItemUpdate(item as CFDictionary, attributes as CFDictionary)
    if status == errSecItemNotFound {
      status = SecItemAdd(item.merging(attributes) { $1 } as CFDictionary, nil)
    }
    guard status == errSecSuccess else { throw Failure(status: status) }
  }

  func delete() throws {
    let status = SecItemDelete(item as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw Failure(status: status)
    }
  }

  private var item: [CFString: Any] {
    [
      kSecClass: kSecClassGenericPassword,
      kSecAttrService: service,
      kSecAttrAccount: account,
      kSecAttrSynchronizable: false,
    ]
  }
}
