import Foundation
import SQLite3

/// Copies the journal to a file beside it before its schema changes, and
/// proves the copy is good by opening it and counting its entries.
///
/// Nothing in this version removes the finished copy.
enum JournalSafeCopy {
  /// Where the copy of a database goes: `journal.sqlite` is copied to
  /// `journal-before-sync.sqlite`.
  static func path(for databasePath: String) -> String {
    let url = URL(fileURLWithPath: databasePath)
    let name = url.deletingPathExtension().lastPathComponent + "-before-sync"
    let copy = url.deletingLastPathComponent().appendingPathComponent(name)
    return url.pathExtension.isEmpty ? copy.path : copy.appendingPathExtension(url.pathExtension).path
  }

  /// Copies an open database with SQLite's backup API, then checks the copy.
  ///
  /// The work happens in a `.partial` file that takes the final name only once
  /// it has passed, so a file with that name is always whole, even if the app
  /// is stopped halfway.
  ///
  /// - Throws: `JournalDatabaseError` if the copy can't be made or checked.
  static func make(of source: OpaquePointer, at path: String) throws {
    let partialPath = path + ".partial"
    // Left behind only if an earlier attempt was cut short.
    try? FileManager.default.removeItem(atPath: partialPath)
    defer { try? FileManager.default.removeItem(atPath: partialPath) }

    let expected = try countEntries(in: source)
    try copyPages(from: source, to: partialPath)
    try check(copyAt: partialPath, holds: expected)

    // `rename` swaps the file in as one step.
    guard rename(partialPath, path) == 0 else {
      throw JournalDatabaseError.failedToCopy(String(cString: strerror(errno)))
    }
  }

  /// Opens the copy on its own and counts what is in it.
  static func check(copyAt path: String, holds expected: Int) throws {
    let found = try withDatabase(at: path, flags: SQLITE_OPEN_READONLY) { try countEntries(in: $0) }
    guard found == expected else {
      throw JournalDatabaseError.failedToCopy("the copy has \(found) of \(expected) entries")
    }
  }

  private static func copyPages(from source: OpaquePointer, to path: String) throws {
    try withDatabase(at: path, flags: SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE) { copy in
      guard let backup = sqlite3_backup_init(copy, "main", source, "main") else {
        throw failure(copy)
      }
      let stepped = sqlite3_backup_step(backup, -1)
      let finished = sqlite3_backup_finish(backup)
      guard stepped == SQLITE_DONE, finished == SQLITE_OK else {
        throw JournalDatabaseError.failedToCopy(String(cString: sqlite3_errstr(stepped)))
      }
    }
  }

  private static func countEntries(in db: OpaquePointer) throws -> Int {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM journal_entry", -1, &statement, nil) == SQLITE_OK else {
      throw failure(db)
    }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else { throw failure(db) }
    return Int(sqlite3_column_int64(statement, 0))
  }

  private static func withDatabase<Result>(
    at path: String,
    flags: Int32,
    _ body: (OpaquePointer) throws -> Result
  ) throws -> Result {
    var pointer: OpaquePointer?
    let opened = sqlite3_open_v2(path, &pointer, flags, nil)
    // SQLite hands back a connection to close even when it couldn't open.
    defer { sqlite3_close(pointer) }
    guard opened == SQLITE_OK, let pointer else {
      throw JournalDatabaseError.failedToCopy(String(cString: sqlite3_errstr(opened)))
    }
    return try body(pointer)
  }

  private static func failure(_ db: OpaquePointer) -> JournalDatabaseError {
    .failedToCopy(String(cString: sqlite3_errmsg(db)))
  }
}
