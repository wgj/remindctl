import Foundation

public struct BoardSection: Codable, Sendable, Equatable {
  public let id: String            // UUID string
  public let name: String

  public init(id: String, name: String) {
    self.id = id
    self.name = name
  }
}

public struct BoardCard: Codable, Sendable, Equatable {
  public let id: String            // UUID string (matches membership.memberID)
  public let eventKitID: String?   // best-effort
  public let title: String
  public let notes: String?
  public let isCompleted: Bool
  public let dueDate: Date?
  public let priority: ReminderPriority
  public let sectionID: String?
  public let sectionName: String?

  public init(
    id: String,
    eventKitID: String?,
    title: String,
    notes: String?,
    isCompleted: Bool,
    dueDate: Date?,
    priority: ReminderPriority,
    sectionID: String?,
    sectionName: String?
  ) {
    self.id = id
    self.eventKitID = eventKitID
    self.title = title
    self.notes = notes
    self.isCompleted = isCompleted
    self.dueDate = dueDate
    self.priority = priority
    self.sectionID = sectionID
    self.sectionName = sectionName
  }
}

public struct BoardView: Codable, Sendable, Equatable {
  public let listName: String
  public let sections: [BoardSection]
  public let cards: [BoardCard]

  public init(listName: String, sections: [BoardSection], cards: [BoardCard]) {
    self.listName = listName
    self.sections = sections
    self.cards = cards
  }
}
