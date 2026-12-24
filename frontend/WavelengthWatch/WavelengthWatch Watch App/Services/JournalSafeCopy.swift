import Foundation
import SQLite3

/// A copy of the journal, made and checked before its tables change for sync.
///
/// The watch may hold the only copy of someone's history. If a later step ever
/// damages `journal.sqlite`, this file beside it is whole.
enum JournalSafeCopy {
  enum Failure: Error, Equatable, LocalizedError {
    case notCopied(String)
    case notRemoved(String)
    case damaged(String)
    case countDiffers(expected: Int, found: Int)

    var errorDescription: String? {
      switch self {
      case let .notCopied(message): "copy failed: \(message)"
      case let .notRemoved(message): "copy can't be removed: \(message)"
      case let .damaged(message): "copy is damaged: \(message)"
      case let .countDiffers(expected, found): "copy has \(found) of \(expected) entries"
      }
    }
  }

  /// `journal.sqlite` is copied to `journal-before-sync.sqlite` beside it.
  static func path(forDatabaseAt databasePath: String) -> String {
    let database = URL(fileURLWithPath: databasePath)
    let name = database.deletingPathExtension().lastPathComponent
    return database.deletingLastPathComponent()
      .appendingPathComponent("\(name)-before-sync.sqlite").path
  }

  /// Where a copy made now goes. The first copy is never replaced: an upgrade
  /// that failed after it may already have tidied old values. Tries after that
  /// share one other file, so they can't fill the watch.
  static func nextPath(forDatabaseAt databasePath: String) -> String {
    let first = path(forDatabaseAt: databasePath)
    guard FileManager.default.fileExists(atPath: first) else { return first }
    return retryPath(for: first)
  }

  private static func retryPath(for first: String) -> String {
    let retry = URL(fileURLWithPath: first)
    let name = retry.deletingPathExtension().lastPathComponent
    return retry.deletingLastPathComponent().appendingPathComponent("\(name)-retry.sqlite").path
  }

  /// Removes every copy, and the old upload's queue, which holds entries too.
  /// Only for someone who asked to erase their entries.
  static func removeAll(besideDatabaseAt databasePath: String) throws {
    let folder = URL(fileURLWithPath: databasePath).deletingLastPathComponent()
    let first = path(forDatabaseAt: databasePath)
    let files = [first, retryPath(for: first), folder.appendingPathComponent("journal_queue.sqlite").path]
    for file in files.flatMap({ [$0, $0 + ".partial"] }) {
      for suffix in ["", "-journal", "-wal", "-shm"] where unlink(file + suffix) != 0 && errno != ENOENT {
        throw Failure.notRemoved(String(cString: strerror(errno)))
      }
    }
  }

  /// Copies the open database to `copyPath` and checks the result.
  ///
  /// The copy is built and checked under another name, so `copyPath` only ever
  /// holds a copy that passed, and an earlier good one survives a failure.
  static func make(of db: OpaquePointer, at copyPath: String) throws {
    let partialPath = copyPath + ".partial"
    removePartial(at: partialPath)
    defer { removePartial(at: partialPath) }

    try copy(db, to: partialPath)
    try check(copyAt: partialPath, expectedCount: countEntries(in: db))

    guard rename(partialPath, copyPath) == 0 else {
      throw Failure.notCopied(String(cString: strerror(errno)))
    }
  }

  /// Opens the copy on its own, and checks that it is sound and complete.
  static func check(copyAt path: String, expectedCount: Int) throws {
    let copy = try open(path, flags: SQLITE_OPEN_READONLY)
    defer { sqlite3_close(copy) }

    let integrity = try firstValue("PRAGMA integrity_check", in: copy)
    guard integrity == "ok" else {
      throw Failure.damaged(integrity ?? "no answer")
    }
    let found = try countEntries(in: copy)
    guard found == expectedCount else {
      throw Failure.countDiffers(expected: expectedCount, found: found)
    }
  }

  private static func copy(_ db: OpaquePointer, to path: String) throws {
    let destination = try open(path, flags: SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE)
    defer { sqlite3_close(destination) }

    guard let backup = sqlite3_backup_init(destination, "main", db, "main") else {
      throw Failure.notCopied(String(cString: sqlite3_errmsg(destination)))
    }
    let stepResult = sqlite3_backup_step(backup, -1)
    let finishResult = sqlite3_backup_finish(backup)
    guard stepResult == SQLITE_DONE, finishResult == SQLITE_OK else {
      let code = finishResult == SQLITE_OK ? stepResult : finishResult
      throw Failure.notCopied(String(cString: sqlite3_errstr(code)))
    }
  }

  private static func open(_ path: String, flags: Int32) throws -> OpaquePointer {
    var connection: OpaquePointer?
    let result = sqlite3_open_v2(path, &connection, flags, nil)
    guard result == SQLITE_OK, let connection else {
      sqlite3_close(connection)
      throw Failure.notCopied(String(cString: sqlite3_errstr(result)))
    }
    return connection
  }

  private static func countEntries(in db: OpaquePointer) throws -> Int {
    let count = try firstValue("SELECT COUNT(*) FROM journal_entry", in: db)
    guard let count = count.flatMap({ Int($0) }) else {
      throw Failure.damaged("entries can't be counted")
    }
    return count
  }

  private static func firstValue(_ sql: String, in db: OpaquePointer) throws -> String? {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
      throw Failure.damaged(String(cString: sqlite3_errmsg(db)))
    }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else {
      throw Failure.damaged(String(cString: sqlite3_errmsg(db)))
    }
    return sqlite3_column_text(statement, 0).map { String(cString: $0) }
  }

  /// Removes an unfinished copy, with the rollback file SQLite may have left
  /// beside it: a stale one would be applied to the next copy.
  private static func removePartial(at path: String) {
    unlink(path)
    unlink(path + "-journal")
  }
}
