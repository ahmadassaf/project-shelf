import SwiftUI

struct MissingStarsCloneReview: View {
  @State private var selection: MissingStarsSelection

  let root: URL
  let isBusy: Bool
  @Binding var fillFinderOnSync: Bool
  let onCancel: () -> Void
  let onClone: ([RemoteProject]) -> Void

  init(
    selection: MissingStarsSelection, root: URL, isBusy: Bool, fillFinderOnSync: Binding<Bool>,
    onCancel: @escaping () -> Void, onClone: @escaping ([RemoteProject]) -> Void
  ) {
    _selection = State(initialValue: selection)
    self.root = root
    self.isBusy = isBusy
    _fillFinderOnSync = fillFinderOnSync
    self.onCancel = onCancel
    self.onClone = onClone
  }

  var body: some View {
    let count = selection.selectedIDs.count
    VStack(alignment: .leading, spacing: 14) {
      VStack(alignment: .leading, spacing: 6) {
        Text("Review missing stars").font(.title2.weight(.semibold))
        Label {
          Text("Clone into " + (root.path as NSString).abbreviatingWithTildeInPath)
            .lineLimit(1).truncationMode(.middle)
        } icon: {
          Image(systemName: "folder")
        }
        .font(.callout).foregroundStyle(.secondary).help(root.path)
      }
      HStack {
        Text("\(count.formatted()) of \(selection.repositories.count.formatted()) selected")
          .font(.callout.weight(.medium)).monospacedDigit()
        Spacer()
        Button("Select all") {
          selection.selectedIDs = Set(selection.repositories.map(\.id))
        }.disabled(isBusy || count == selection.repositories.count)
        Button("Deselect all") {
          selection.selectedIDs.removeAll()
        }.disabled(isBusy || count == 0)
      }
      List(selection.repositories) { repo in
        let name = repo.slug.split(separator: "/").last.map(String.init) ?? repo.slug
        let destination = root.appendingPathComponent(name, isDirectory: true)
        Toggle(
          isOn: Binding(
            get: { selection.selectedIDs.contains(repo.id) },
            set: { checked in
              if checked {
                selection.selectedIDs.insert(repo.id)
              } else {
                selection.selectedIDs.remove(repo.id)
              }
            })
        ) {
          VStack(alignment: .leading, spacing: 4) {
            Text(repo.slug).font(.body.weight(.semibold)).lineLimit(1).truncationMode(.middle)
              .help(repo.slug)
            if !repo.description.isEmpty {
              Text(repo.description).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                .help(repo.description)
            }
            Text((destination.path as NSString).abbreviatingWithTildeInPath)
              .font(.caption.monospaced()).foregroundStyle(.secondary)
              .lineLimit(1).truncationMode(.middle).help(destination.path)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentShape(Rectangle())
        }
        .toggleStyle(.checkbox)
        .accessibilityLabel(repo.slug)
        .accessibilityHint("Clone into \(destination.path)")
        .disabled(isBusy)
        .padding(.vertical, 5)
      }
      .listStyle(.inset(alternatesRowBackgrounds: true))
      .frame(height: min(265, max(80, CGFloat(selection.repositories.count) * 75)))
      Toggle(isOn: $fillFinderOnSync) {
        VStack(alignment: .leading, spacing: 3) {
          Text("Fill on clone and sync")
          Text("Fill missing Finder tags and comments from GitHub.")
            .font(.caption).foregroundStyle(.secondary)
        }
      }
      .toggleStyle(.checkbox).disabled(isBusy)
      HStack {
        Spacer()
        Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
        Button(count == 1 ? "Clone 1 repository" : "Clone \(count.formatted()) repositories") {
          let chosen = selection.selected
          guard !isBusy, !chosen.isEmpty else { return }
          onClone(chosen)
        }
        .keyboardShortcut(.defaultAction)
        .disabled(isBusy || count == 0)
      }
    }
    .padding(22)
    .frame(width: 550)
  }
}
