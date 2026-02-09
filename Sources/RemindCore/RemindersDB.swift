import Foundation
import SQLite3

public enum RemindersDBError: LocalizedError {
  case notFound
  case openFailed(String)
  case queryFailed(String)
  case listNotFound(String)
  case invalidData(String)
  case ambiguousTitle(String, matches: [String])
  case reminderNotFound(String)
  case sectionNotFound(String)
  case readOnly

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
    case .ambiguousTitle(let title, let matches):
      return "Multiple reminders matched title \"\(title)\": \(matches.joined(separator: ", "))"
    case .reminderNotFound(let title):
      return "Reminder not found: \"\(title)\""
    case .sectionNotFound(let section):
      return "Section not found: \"\(section)\""
    case .readOnly:
      return "Reminders DB is opened read-only"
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
  private let readOnly: Bool

  public init(store: StoreInfo, readOnly: Bool = true) throws {
    var ptr: OpaquePointer?
    let flags = readOnly ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE)
    if sqlite3_open_v2(store.path, &ptr, flags, nil) != SQLITE_OK {
      let msg = String(cString: sqlite3_errmsg(ptr))
      sqlite3_close(ptr)
      throw RemindersDBError.openFailed(msg)
    }
    self.db = ptr!
    self.store = store
    self.readOnly = readOnly

    // Be polite if Reminders.app has the DB locked.
    sqlite3_busy_timeout(self.db, 2500)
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
    let sections = try query(sql: sql, bind: { stmt in
      sqlite3_bind_int64(stmt, 1, listPK)
    }) { stmt in
      let name = columnText(stmt, index: 0) ?? ""
      let uuid = columnUUID(stmt, index: 1) ?? ""
      return BoardSection(id: uuid, name: name)
    }

    // Try to respect section ordering data if present (forward-compatible).
    do {
      if let orderedIDs = try fetchSectionOrdering(listPK: listPK), !orderedIDs.isEmpty {
        let map = Dictionary(uniqueKeysWithValues: sections.map { ($0.id.lowercased(), $0) })
        var out: [BoardSection] = []
        var seen = Set<String>()
        for id in orderedIDs {
          let key = id.lowercased()
          if let s = map[key] {
            out.append(s)
            seen.insert(key)
          }
        }
        // Append any sections not covered by ordering data.
        for s in sections where !seen.contains(s.id.lowercased()) {
          out.append(s)
        }
        return out
      }
    } catch {
      // Ignore ordering data if format changed.
    }

    return sections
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
    let dict: [String: Any]
    do {
      dict = try fetchMembershipJSONRoot(listPK: listPK)
    } catch {
      // Best-effort: if format changes, return empty map rather than fail the whole command.
      return [:]
    }
    guard let memberships = dict["memberships"] as? [[String: Any]] else {
      return [:]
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

  private func resolveListCloudStatePK(listPK: Int64) throws -> Int64 {
    let sql = "SELECT ZCKCLOUDSTATE FROM ZREMCDBASELIST WHERE Z_PK = ? LIMIT 1"
    let rows = try query(sql: sql, bind: { stmt in
      sqlite3_bind_int64(stmt, 1, listPK)
    }) { stmt in
      sqlite3_column_int64(stmt, 0)
    }
    guard let pk = rows.first, pk != 0 else {
      throw RemindersDBError.invalidData("Missing CloudKit state for list")
    }
    return pk
  }

  private func bumpListMergeableToken(listPK: Int64, key: String, now: Double) throws {
    let sql = "SELECT ZRESOLUTIONTOKENMAP_V3_JSONDATA FROM ZREMCDBASELIST WHERE Z_PK = ? LIMIT 1"
    let blobs = try query(sql: sql, bind: { stmt in
      sqlite3_bind_int64(stmt, 1, listPK)
    }) { stmt in
      columnBlob(stmt, index: 0)
    }
    guard let data = blobs.first ?? nil else { return }

    let obj = try JSONSerialization.jsonObject(with: data)
    guard var dict = obj as? [String: Any], var map = dict["map"] as? [String: Any] else { return }

    guard var entry = map[key] as? [String: Any] else { return }
    let counter = (entry["counter"] as? Int ?? 0) + 1
    entry["counter"] = counter
    entry["modificationTime"] = now
    map[key] = entry

    dict["map"] = map
    let out = try JSONSerialization.data(withJSONObject: dict, options: [])

    try exec(
      sql: "UPDATE ZREMCDBASELIST SET ZRESOLUTIONTOKENMAP_V3_JSONDATA = ?, Z_OPT = Z_OPT + 2 WHERE Z_PK = ?",
      bind: { stmt in
        _ = out.withUnsafeBytes { buf in
          sqlite3_bind_blob(stmt, 1, buf.baseAddress, Int32(buf.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        sqlite3_bind_int64(stmt, 2, listPK)
      }
    )
  }

  private func bumpReminderCloudState(listPK: Int64, reminderID: String, now: Double) throws {
    // Resolve reminder Z_PK by UUID string (reminderID is UUID string)
    let sql = "SELECT Z_PK FROM ZREMCDREMINDER WHERE ZLIST = ? AND lower(hex(ZIDENTIFIER)) = lower(replace(?, '-', '')) LIMIT 1"
    let rows = try query(sql: sql, bind: { stmt in
      sqlite3_bind_int64(stmt, 1, listPK)
      let destructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
      sqlite3_bind_text(stmt, 2, reminderID, -1, destructor)
    }) { stmt in
      sqlite3_column_int64(stmt, 0)
    }
    guard let reminderPK = rows.first, reminderPK != 0 else { return }

    // Find cloudstate row for this reminder.
    let csRows = try query(sql: "SELECT Z_PK FROM ZREMCKCLOUDSTATE WHERE ZREMINDER = ? LIMIT 1", bind: { stmt in
      sqlite3_bind_int64(stmt, 1, reminderPK)
    }) { stmt in
      sqlite3_column_int64(stmt, 0)
    }
    guard let csPK = csRows.first, csPK != 0 else { return }

    try exec(
      sql: "UPDATE ZREMCKCLOUDSTATE SET ZCURRENTLOCALVERSION = ZCURRENTLOCALVERSION + 2, ZLATESTVERSIONSYNCEDTOCLOUD = ZLATESTVERSIONSYNCEDTOCLOUD + 2, ZLOCALVERSIONDATE = ? WHERE Z_PK = ?",
      bind: { stmt in
        sqlite3_bind_double(stmt, 1, now)
        sqlite3_bind_int64(stmt, 2, csPK)
      }
    )
  }

  private func resolveSectionID(listPK: Int64, name: String) throws -> String? {
    let sql = "SELECT ZIDENTIFIER FROM ZREMCDBASESECTION WHERE ZLIST = ? AND ZDISPLAYNAME = ? LIMIT 1"
    let rows = try query(sql: sql, bind: { stmt in
      sqlite3_bind_int64(stmt, 1, listPK)
      let destructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
      sqlite3_bind_text(stmt, 2, name, -1, destructor)
    }) { stmt in
      columnUUID(stmt, index: 0)
    }
    return rows.first ?? nil
  }

  private func resolveReminderIDs(listPK: Int64, title: String) throws -> [String] {
    let sql = "SELECT ZIDENTIFIER FROM ZREMCDREMINDER WHERE ZLIST = ? AND ZTITLE = ?"
    return try query(sql: sql, bind: { stmt in
      sqlite3_bind_int64(stmt, 1, listPK)
      let destructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
      sqlite3_bind_text(stmt, 2, title, -1, destructor)
    }) { stmt in
      columnUUID(stmt, index: 0) ?? ""
    }.filter { !$0.isEmpty }
  }

  private func fetchMembershipJSONRoot(listPK: Int64) throws -> [String: Any] {
    // ZREMCDBASELIST.ZMEMBERSHIPSOFREMINDERSINSECTIONSASDATA is JSON today, but
    // treat it as an opaque blob and attempt multiple decoders for forward compatibility.
    let sql = "SELECT ZMEMBERSHIPSOFREMINDERSINSECTIONSASDATA FROM ZREMCDBASELIST WHERE Z_PK = ? LIMIT 1"
    let blobs = try query(sql: sql, bind: { stmt in
      sqlite3_bind_int64(stmt, 1, listPK)
    }) { stmt in
      columnBlob(stmt, index: 0)
    }

    guard let data = blobs.first ?? nil else {
      return ["minimumSupportedVersion": 0, "memberships": []]
    }

    let dict = try decodeDictionary(from: data)
    return dict
  }

  private func fetchSectionOrdering(listPK: Int64) throws -> [String]? {
    // ZREMCDBASELIST.ZSECTIONIDSORDERINGASDATA holds a JSON/plist blob with orderedIdentifiers.
    let sql = "SELECT ZSECTIONIDSORDERINGASDATA FROM ZREMCDBASELIST WHERE Z_PK = ? LIMIT 1"
    let blobs = try query(sql: sql, bind: { stmt in
      sqlite3_bind_int64(stmt, 1, listPK)
    }) { stmt in
      columnBlob(stmt, index: 0)
    }

    guard let data = blobs.first ?? nil else { return nil }
    let dict = try decodeDictionary(from: data)
    guard let ordered = dict["orderedIdentifiers"] as? [String] else { return nil }
    return ordered
  }

  private func decodeDictionary(from data: Data) throws -> [String: Any] {
    // Try JSON first
    do {
      let obj = try JSONSerialization.jsonObject(with: data)
      if let dict = obj as? [String: Any] {
        return dict
      }
    } catch {
      // fallthrough
    }

    // Try property list (binary or XML)
    do {
      let obj = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
      if let dict = obj as? [String: Any] {
        return dict
      }
    } catch {
      // fallthrough
    }

    throw RemindersDBError.invalidData("Unsupported blob format")
  }

  private func exec(sql: String, bind: ((OpaquePointer) -> Void)? = nil) throws {
    var stmt: OpaquePointer?
    if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK {
      throw RemindersDBError.queryFailed(String(cString: sqlite3_errmsg(db)))
    }
    defer { sqlite3_finalize(stmt) }
    if let stmt, let bind {
      bind(stmt)
    }
    let rc = sqlite3_step(stmt)
    guard rc == SQLITE_DONE else {
      throw RemindersDBError.queryFailed(String(cString: sqlite3_errmsg(db)))
    }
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
