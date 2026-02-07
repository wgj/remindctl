import Commander
import Foundation
import RemindCore

enum BoardCommand {
  static var spec: CommandSpec {
    CommandSpec(
      name: "board",
      abstract: "Kanban-style view (sections) for a list (experimental)",
      discussion: "Reads Reminders.app section metadata from the local Reminders database. This is experimental and may break on macOS updates.",
      signature: CommandSignatures.withRuntimeFlags(
        CommandSignature(
          arguments: [
            .make(label: "name", help: "List name")
          ]
        )
      ),
      usageExamples: [
        "remindctl board Tasklist",
        "remindctl board Tasklist --json",
      ]
    ) { values, runtime in
      let name = values.argument(0) ?? ""

      // Reminders permission is still required (mostly for user expectation / privacy),
      // even though we read the DB directly.
      let store = RemindersStore()
      try await store.requestAccess()

      let db = try RemindersDB(store: RemindersDB.defaultStore())
      let view = try db.board(listName: name)

      if runtime.outputFormat == .json {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(view)
        Swift.print(String(decoding: data, as: UTF8.self))
        return
      }

      // Plain output
      Swift.print("\(view.listName) — sections: \(view.sections.count), cards: \(view.cards.count)")
      Swift.print("")

      let cardsBySection: [String: [BoardCard]] = Dictionary(grouping: view.cards) { card in
        (card.sectionID ?? "__none__").lowercased()
      }

      func printSection(_ name: String, id: String) {
        let key = id.lowercased()
        let cards = (cardsBySection[key] ?? []).filter { !$0.isCompleted }
        Swift.print("[\(name)] (\(cards.count))")
        for c in cards.prefix(50) {
          Swift.print("- \(c.title)")
        }
        if cards.count > 50 {
          Swift.print("  … +\(cards.count - 50) more")
        }
        Swift.print("")
      }

      for s in view.sections {
        printSection(s.name, id: s.id)
      }

      let unsectioned = (cardsBySection["__none__"] ?? []).filter { !$0.isCompleted }
      if !unsectioned.isEmpty {
        Swift.print("[Unsectioned] (\(unsectioned.count))")
        for c in unsectioned.prefix(50) {
          Swift.print("- \(c.title)")
        }
      }
    }
  }
}
