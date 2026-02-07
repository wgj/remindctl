import Foundation
import SQLite3

public enum RemindersDBError: LocalizedError {
  case notFound
  case openFailed(String)
  case queryFailed(String)
  case listNotFound(String)
  case invalidData(String)

  public var errorDescription: String? {
    switch self {
    case .notFound:
      return "Reminders database not found"
    case .openFailed(let msg):
      return "Failed to open Reminders database: \(msg)"
    case .queryFailed(let msg):
      return "Reminders database query failed: \(msg)"
    case .listNotFound(let name):
      return "List not found in Reminders DB: \"\(name)\""
    case .invalidData(let msg):
      return "Invalid Reminders DB data: \(msg)"
    }
  }
}

public final class RemindersDB {
  public struct StoreInfo: Sendable {
    public let path: String
    public init(path: String) { self.path = path }
  }

  private let db: OpaquePointer
  public let store: StoreInfo

  public init(store: StoreInfo) throws {
    var ptr: OpaquePointer?
    // Open read-only; allow immutable to avoid WAL headaches when we copy.
    let flags = SQLITE_OPEN_READONLY
    if sqlite3_open_v2(store.path, &ptr, flags, nil) != SQLITE_OK {
      let msg = String(cString: sqlite3_errmsg(ptr))
      sqlite3_close(ptr)
      throw RemindersDBError.openFailed(msg)
    }
    self.db = ptr!
    self.store = store
  }

  deinit {
    sqlite3_close(db)
  }

  public static func defaultStore() throws -> StoreInfo {
    // Apple Reminders group container
    // ~/Library/Group Containers/group.com.apple.reminders/Container_v1/Stores/Data-*.sqlite
    let home = FileManager.default.homeDirectoryForCurrentUser
    let storesDir = home
      .appendingPathComponent("Library/Group Containers/group.com.apple.reminders/Container_v1/Stores")

    guard let items = try? FileManager.default.contentsOfDirectory(
      at: storesDir,
      includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
      options: [.skipsHiddenFiles]
    ) else {
      throw RemindersDBError.notFound
    }

    let candidates = items.filter { url in
      url.pathExtension == "sqlite" && url.lastPathComponent.hasPrefix("Data-")
    }

    let sorted = candidates.sorted { a, b in
      let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
      let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
      return da > db
    }

    guard let best = sorted.first else {
      throw RemindersDBError.notFound
    }
    return StoreInfo(path: best.path)
  }

  public func board(listName: String) throws -> BoardView {
    let listPK = try resolveListPK(name: listName)
    let sections = try fetchSections(listPK: listPK)
    let sectionNameById = Dictionary(uniqueKeysWithValues: sections.map { ($0.id.lowercased(), $0.name) })

    let membership = try fetchMembershipMap(listPK: listPK)

    let cards = try fetchCards(listPK: listPK).map { card in
      let sid = membership[card.id.lowercased()]
      let sname = sid.flatMap { sectionNameById[$0.lowercased()] }
      return BoardCard(
        id: card.id,
        eventKitID: card.eventKitID,
        title: card.title,
        notes: card.notes,
        isCompleted: card.isCompleted,
        dueDate: card.dueDate,
        priority: card.priority,
        sectionID: sid,
        sectionName: sname
      )
    }

    return BoardView(listName: listName, sections: sections, cards: cards)
  }

  // MARK: - Queries

  private func resolveListPK(name: String) throws -> Int64 {
    // ZREMCDBASELIST: Z_PK, ZNAME
    let sql = "SELECT Z_PK FROM ZREMCDBASELIST WHERE ZNAME = ? LIMIT 1"
    let rows = try query(sql: sql, bind: { stmt in
      // SQLITE_TRANSIENT isn't always imported into Swift; pass a copy destructor.
      let destructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
      sqlite3_bind_text(stmt, 1, name, -1, destructor)
    }) { stmt in
      sqlite3_column_int64(stmt, 0)
    }
    guard let pk = rows.first else {
      throw RemindersDBError.listNotFound(name)
    }
    return pk
  }

  private func fetchSections(listPK: Int64) throws -> [BoardSection] {
    // ZREMCDBASESECTION: ZDISPLAYNAME, ZIDENTIFIER (16-byte UUID blob), ZLIST
    let sql = "SELECT ZDISPLAYNAME, ZIDENTIFIER FROM ZREMCDBASESECTION WHERE ZLIST = ? ORDER BY Z_PK ASC"
    return try query(sql: sql, bind: { stmt in
      sqlite3_bind_int64(stmt, 1, listPK)
    }) { stmt in
      let name = columnText(stmt, index: 0) ?? ""
      let uuid = columnUUID(stmt, index: 1) ?? ""
      return BoardSection(id: uuid, name: name)
    }
  }

  private struct RawCard {
    let id: String
    let eventKitID: String?
    let title: String
    let notes: String?
    let isCompleted: Bool
    let dueDate: Date?
    let priority: ReminderPriority
  }

  private func fetchCards(listPK: Int64) throws -> [RawCard] {
    // ZREMCDREMINDER: ZTITLE, ZNOTES, ZCOMPLETED, ZDUEDATE (timestamp), ZPRIORITY, ZIDENTIFIER (uuid blob), ZDACALENDARITEMUNIQUEIDENTIFIER
    let sql = "SELECT ZIDENTIFIER, ZDACALENDARITEMUNIQUEIDENTIFIER, ZTITLE, ZNOTES, ZCOMPLETED, ZDUEDATE, ZPRIORITY FROM ZREMCDREMINDER WHERE ZLIST = ?"
    return try query(sql: sql, bind: { stmt in
      sqlite3_bind_int64(stmt, 1, listPK)
    }) { stmt in
      let id = columnUUID(stmt, index: 0) ?? ""
      let eventKitID = columnText(stmt, index: 1)
      let title = columnText(stmt, index: 2) ?? ""
      let notes = columnText(stmt, index: 3)
      let completed = sqlite3_column_int(stmt, 4) != 0
      let due = columnDate(stmt, index: 5)
      let pri = Int(sqlite3_column_int(stmt, 6))
      return RawCard(
        id: id,
        eventKitID: eventKitID,
        title: title,
        notes: notes,
        isCompleted: completed,
        dueDate: due,
        priority: ReminderPriority(eventKitValue: pri)
      )
    }
  }

  private func fetchMembershipMap(listPK: Int64) throws -> [String: String] {
    // ZREMCDBASELIST.ZMEMBERSHIPSOFREMINDERSINSECTIONSASDATA is UTF-8 JSON.
    let sql = "SELECT ZMEMBERSHIPSOFREMINDERSINSECTIONSASDATA FROM ZREMCDBASELIST WHERE Z_PK = ? LIMIT 1"
    let blobs = try query(sql: sql, bind: { stmt in
      sqlite3_bind_int64(stmt, 1, listPK)
    }) { stmt in
      columnBlob(stmt, index: 0)
    }

    guard let data = blobs.first ?? nil else {
      return [:]
    }
    let obj = try JSONSerialization.jsonObject(with: data)
    guard let dict = obj as? [String: Any], let memberships = dict["memberships"] as? [[String: Any]] else {
      throw RemindersDBError.invalidData("Unexpected memberships JSON")
    }

    var map: [String: String] = [:]
    for m in memberships {
      guard let groupID = (m["groupID"] as? String), let memberID = (m["memberID"] as? String) else {
        continue
      }
      map[memberID.lowercased()] = groupID
    }
    return map
  }

  // MARK: - SQLite helpers

  private func query<T>(sql: String, bind: (OpaquePointer) -> Void, row: (OpaquePointer) -> T) throws -> [T] {
    var stmt: OpaquePointer?
    if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK {
      throw RemindersDBError.queryFailed(String(cString: sqlite3_errmsg(db)))
    }
    defer { sqlite3_finalize(stmt) }

    if let stmt { bind(stmt) }

    var out: [T] = []
    while true {
      let rc = sqlite3_step(stmt)
      if rc == SQLITE_ROW {
        out.append(row(stmt!))
      } else if rc == SQLITE_DONE {
        break
      } else {
        throw RemindersDBError.queryFailed(String(cString: sqlite3_errmsg(db)))
      }
    }
    return out
  }

  private func columnText(_ stmt: OpaquePointer, index: Int32) -> String? {
    guard let c = sqlite3_column_text(stmt, index) else { return nil }
    return String(cString: c)
  }

  private func columnBlob(_ stmt: OpaquePointer, index: Int32) -> Data? {
    guard let bytes = sqlite3_column_blob(stmt, index) else { return nil }
    let len = Int(sqlite3_column_bytes(stmt, index))
    return Data(bytes: bytes, count: len)
  }

  private func columnUUID(_ stmt: OpaquePointer, index: Int32) -> String? {
    guard let blob = sqlite3_column_blob(stmt, index) else { return nil }
    let len = Int(sqlite3_column_bytes(stmt, index))
    guard len == 16 else { return nil }
    let data = Data(bytes: blob, count: len)
    return UUID(uuid: (
      data[0], data[1], data[2], data[3],
      data[4], data[5], data[6], data[7],
      data[8], data[9], data[10], data[11],
      data[12], data[13], data[14], data[15]
    )).uuidString.lowercased()
  }

  private func columnDate(_ stmt: OpaquePointer, index: Int32) -> Date? {
    // CoreData-style timestamps are stored as seconds since reference date (2001-01-01) in many Apple DBs,
    // but Reminders seems to store as UNIX? We observed ISO in EventKit, but DB is a TIMESTAMP.
    // sqlite3 returns double for timestamp columns.
    if sqlite3_column_type(stmt, index) == SQLITE_NULL { return nil }
    let val = sqlite3_column_double(stmt, index)

    // Heuristic: if it's huge, assume unix seconds; if it's around ~7e8 (like 2026 in CFAbsoluteTime), treat as CFAbsoluteTime.
    if val > 2_000_000_000 {
      return Date(timeIntervalSince1970: val)
    }
    // CFAbsoluteTime is seconds since 2001-01-01
    return Date(timeIntervalSinceReferenceDate: val)
  }
}
