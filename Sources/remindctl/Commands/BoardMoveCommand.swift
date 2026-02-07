import Commander
import Foundation
import RemindCore

enum BoardMoveCommand {
  static var spec: CommandSpec {
    CommandSpec(
      name: "board-move",
      abstract: "Move a reminder between sections (EXPERIMENTAL / DB WRITE)",
      discussion: "Writes directly to the Reminders.app local database. Reminders.app should be closed. A DB backup is strongly recommended.",
      signature: CommandSignatures.withRuntimeFlags(
        CommandSignature(
          arguments: [
            .make(label: "list", help: "List name")
          ],
          options: [
            .make(label: "title", names: [.long("title")], help: "Exact reminder title", parsing: .singleValue),
            .make(label: "to", names: [.long("to"), .aliasLong("section")], help: "Exact section name (omit to unsection)", parsing: .singleValue),
          ],
          flags: [
            .make(label: "force", names: [.short("f"), .long("force")], help: "Skip confirmation prompt"),
          ]
        )
      ),
      usageExamples: [
        "remindctl board-move Tasklist --title \"Olivia needs praise\" --to \"Active\"",
        "remindctl board-move Tasklist --title \"Foo\"   # moves to unsectioned",
      ]
    ) { values, runtime in
      guard let list = values.argument(0), !list.isEmpty else {
        throw ParsedValuesError.missingArgument("list")
      }
      let title = try values.optionRequired("title")
      let to = values.option("to")
      let force = values.flag("force")

      if !force && !runtime.noInput && Console.isTTY {
        var msg = "Move reminder \"\(title)\" in list \"\(list)\""
        if let to {
          msg += " to section \"\(to)\"?"
        } else {
          msg += " to Unsectioned?"
        }
        msg += "\n\nWARNING: This writes directly to Reminders DB. Make sure Reminders.app is closed."
        if !Console.confirm(msg, defaultValue: false) {
          return
        }
      }

      let store = RemindersStore()
      try await store.requestAccess()

      let db = try RemindersDB(store: RemindersDB.defaultStore(), readOnly: false)
      try db.move(title: title, inList: list, toSection: to)

      if runtime.outputFormat == .standard {
        if let to {
          Swift.print("✓ Moved \"\(title)\" -> \"\(to)\"")
        } else {
          Swift.print("✓ Moved \"\(title)\" -> Unsectioned")
        }
      }
    }
  }
}
