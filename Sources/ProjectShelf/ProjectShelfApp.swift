import AppKit
import SwiftUI

@main
struct ProjectShelfApp: App {
  @StateObject private var store = ShelfStore()

  var body: some Scene {
    Window("Project Shelf", id: "library") {
      LibraryView(store: store)
        .frame(minWidth: 920, minHeight: 550)
        .tint(Color(nsColor: .systemTeal))
        .task { store.start() }
        .alert(
          "Project Shelf",
          isPresented: Binding(
            get: { store.message != nil }, set: { if !$0 { store.message = nil } })
        ) {
          Button("OK") { store.message = nil }
        } message: {
          Text(store.message ?? "")
        }
    }
    .defaultSize(width: 1180, height: 740)
    .windowResizability(.contentMinSize)
    .commands {
      CommandGroup(after: .newItem) {
        Button("Choose Projects Folder…") { store.chooseFolder() }
          .keyboardShortcut("o", modifiers: [.command, .shift]).disabled(store.busy)
        Button("Rescan Library") { store.scan() }.keyboardShortcut("r").disabled(store.busy)
      }
    }
  }
}
