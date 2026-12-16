import Foundation

// The cache and its epoch are protected by lock. Only writeLock spans persistence.
final class MemoryCredentials: @unchecked Sendable {
  private let lock = NSLock()
  private let writeLock = NSLock()
  private var values: [String: String] = [:]
  private var epoch = 0

  func value(for account: String, load: () -> String?) -> String? {
    lock.lock()
    let cached = values[account]
    let generation = epoch
    lock.unlock()
    if let cached { return cached }

    // Security.framework may wait indefinitely. Never hold the cache lock across a call.
    let loaded = load()
    lock.lock()
    defer { lock.unlock() }
    guard epoch == generation else { return nil }
    if let newer = values[account] { return newer }
    guard let loaded, !loaded.isEmpty else { return nil }
    values[account] = loaded
    return loaded
  }

  func contains(_ account: String) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return values[account] != nil
  }

  func save(_ account: String, value: String, persist: () throws -> Void) throws {
    guard !value.isEmpty else { return }
    writeLock.lock()
    defer { writeLock.unlock() }
    lock.lock()
    let unchanged = values[account] == value
    let generation = epoch
    lock.unlock()
    guard !unchanged else { return }
    try persist()
    lock.lock()
    defer { lock.unlock() }
    if generation == epoch { values[account] = value }
  }

  func clear() {
    lock.lock()
    defer { lock.unlock() }
    epoch += 1
    values.removeAll()
  }
}
