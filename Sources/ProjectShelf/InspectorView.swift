import AppKit
import SwiftUI

struct InspectorView: View {
  @ObservedObject var store: ShelfStore
  let local: LocalProject?
  let remote: RemoteProject?
  @State private var editor: LocalProject?
  @State private var confirmFinder = false

  private var catalog: RemoteProject? { remote ?? local.flatMap { store.remote(for: $0) } }
  private var matched: LocalProject? { local ?? remote.flatMap { store.match($0) } }
  private var slug: String? { catalog?.slug ?? matched?.githubSlug }
  private var hasDistinctOrigin: Bool {
    guard let catalog, catalog.source == "Starred", let matched else { return false }
    return matched.githubSlug?.lowercased() != catalog.id
  }
  private var syncTarget: String {
    if let branch = matched?.syncBranch, branch == "main" || branch == "master" { return branch }
    return "main/master"
  }
  private var name: String {
    matched?.name ?? catalog?.slug.components(separatedBy: "/").last ?? ""
  }
  private var tags: [String] {
    matched.map { store.meta($0).tags } ?? catalog.map { TagSuggestions.tags(for: $0) } ?? []
  }
  private var detail: String {
    matched.map { store.meta($0).description } ?? catalog?.description ?? ""
  }
  private let accent = Color(nsColor: .systemTeal)

  var body: some View {
    Group {
      if local == nil && remote == nil {
        ContentUnavailableView(
          "Project details", systemImage: "sidebar.right",
          description: Text("Select a project to inspect its repository, tags and description."))
      } else {
        ScrollView {
          VStack(alignment: .leading, spacing: 19) {
            HStack {
              Image(
                systemName: matched?.isArchive == true
                  ? "archivebox.fill" : matched == nil ? "star.fill" : "folder.fill"
              )
              .font(.system(size: 30, weight: .medium))
              .symbolRenderingMode(.hierarchical)
              .foregroundStyle(accent)
              Spacer()
              if let project = matched {
                Button("Edit details") { editor = project }
                  .controlSize(.small)
                  .disabled(store.busy)
              }
            }
            VStack(alignment: .leading, spacing: 5) {
              Text(name).font(.title2.bold()).textSelection(.enabled)
              if let slug {
                if hasDistinctOrigin {
                  Text("Starred repository").font(.caption).foregroundStyle(.secondary)
                }
                Text(slug).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(
                  .enabled)
                if hasDistinctOrigin {
                  Text("Local origin").font(.caption).foregroundStyle(.secondary).padding(.top, 3)
                  Text(matched?.githubSlug ?? "GitHub origin unavailable")
                    .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
              }
            }
            if !detail.isEmpty {
              Text(detail).font(.callout).lineSpacing(2).textSelection(.enabled)
            } else if let project = matched {
              Button("Add a description") { editor = project }.buttonStyle(.link).disabled(
                store.busy)
            }
            if !tags.isEmpty {
              TagWrap {
                ForEach(tags, id: \.self) { tag in
                  Text(tag).font(.caption.weight(.medium)).lineLimit(2)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(accent.opacity(0.11), in: RoundedRectangle(cornerRadius: 5))
                }
              }
            }
            Divider()
            if let project = matched {
              localFacts(project)
            } else if let remote {
              remoteFacts(remote)
            }
            Divider()
            VStack(alignment: .leading, spacing: 11) {
              if let project = matched {
                Button {
                  NSWorkspace.shared.activateFileViewerSelecting([
                    URL(fileURLWithPath: project.path)
                  ])
                } label: {
                  Label("Show in Finder", systemImage: "folder")
                }
                Button {
                  confirmFinder = true
                } label: {
                  Label("Apply details to Finder…", systemImage: "tag")
                }
                .disabled(store.busy)
              }
              if let slug, let url = URL(string: "https://github.com/" + slug) {
                Link(destination: url) {
                  Label(
                    hasDistinctOrigin ? "Open starred repository" : "Open on GitHub",
                    systemImage: "arrow.up.right.square")
                }
              }
              if hasDistinctOrigin, let origin = matched?.githubSlug,
                let url = URL(string: "https://github.com/" + origin)
              {
                Link(destination: url) {
                  Label("Open local origin on GitHub", systemImage: "arrow.up.right.square")
                }
              }
            }.buttonStyle(.link).font(.callout)
          }
          .padding(20)
          .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
    }
    .sheet(item: $editor) { MetadataEditor(store: store, project: $0, metadata: store.meta($0)) }
    .alert("Apply details to Finder?", isPresented: $confirmFinder) {
      Button("Cancel", role: .cancel) {}
      Button("Apply") { if let project = matched { store.applyToFinder(project) } }
    } message: {
      Text("Replace the Finder tags and comment on \(name) with the details shown here.")
    }
  }

  @ViewBuilder private func localFacts(_ p: LocalProject) -> some View {
    let localOnly = store.isLocalOnly(p)
    let failure = store.syncFailure(for: p)
    VStack(alignment: .leading, spacing: 11) {
      Text("Repository").font(.headline)
      if localOnly {
        Label("Local only", systemImage: "internaldrive").font(.callout.weight(.semibold))
        Text("Project Shelf skips upstream checks and syncs for this checkout.")
          .font(.callout).foregroundStyle(.secondary)
        Button("Enable sync") { store.setLocalOnly(false, for: p) }
          .disabled(store.busy)
      } else if let failure {
        Label("Last sync failed", systemImage: "exclamationmark.circle.fill")
          .font(.callout.weight(.semibold)).foregroundStyle(.red)
        let lines = failure.split(separator: "\n", maxSplits: 1)
        Text(lines.first.map(String.init) ?? failure)
          .font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        if lines.count > 1 {
          DisclosureGroup("Error details") {
            Text(String(lines[1])).font(.caption)
              .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
          }.font(.caption)
        }
        if p.canFetch { syncControls(p) }
        Button("Keep local only") { store.setLocalOnly(true, for: p) }
          .buttonStyle(.link).disabled(store.busy)
          .help("Keep this checkout in the library and exclude it from upstream checks and syncs")
      }
      fact("Collection", p.collection)
      if let branch = p.branch { fact("Checked out", branch) }
      if p.canFetch { fact("Primary branch", syncTarget) }
      if let upstream = p.upstream {
        fact("Upstream", upstream)
      } else if let remote = p.syncRemote {
        fact("Sync remote", remote)
      }
      if p.isGit && !p.isArchive {
        fact("State", p.statusLabel)
        if p.upstream != nil && p.issue == nil {
          fact("Cached comparison", "\(p.ahead) ahead · \(p.behind) behind")
        }
      }
      if let place = store.checkedAt(p) {
        fact("Fetched", place.formatted(date: .abbreviated, time: .shortened))
      }
      if let issue = p.issue {
        Text(issue).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
      }
      if !localOnly, failure == nil,
        let result = store.upstreamRun?.results.last(where: { $0.path == p.path }),
        result.status != .failed
      {
        fact("Last upstream result", result.status.displayLabel)
        if let reason = result.reason {
          Text(reason).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
        }
      } else if !localOnly, p.behind > 0 || p.missingLocalBranch, let reason = p.updateSkipReason,
        reason != p.issue
      {
        Text(reason).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
      }
      if p.isArchive {
        Text("This collection is excluded from Git updates.").font(.caption).foregroundStyle(
          .secondary)
      } else if p.canFetch && !localOnly {
        if store.checkedAt(p) == nil {
          Text("Counts use locally cached Git refs. Check upstream to refresh them.").font(.caption)
            .foregroundStyle(.secondary)
        }
        if failure == nil { syncControls(p) }
      }
      Text("Location").font(.headline).padding(.top, 5)
      Text((p.path as NSString).abbreviatingWithTildeInPath).font(.caption.monospaced())
        .foregroundStyle(.secondary).textSelection(.enabled)
    }
  }

  private func syncControls(_ project: LocalProject) -> some View {
    ViewThatFits(in: .horizontal) {
      HStack { syncButtons(project) }
      VStack(alignment: .leading) { syncButtons(project) }
    }.controlSize(.small).disabled(store.busy || !store.hasInventory)
  }

  @ViewBuilder private func syncButtons(_ project: LocalProject) -> some View {
    let retry = project.canUpdate && store.syncFailure(for: project) != nil
    Button((retry ? "Retry " : "Sync ") + syncTarget) {
      if retry { store.retryFailedUpdates([project]) } else { store.update(project) }
    }
    .buttonStyle(.borderedProminent)
    .help("Fetch and fast-forward the primary branch in this checkout")
    Button("Check upstream") { store.checkUpstreams([project]) }
  }

  @ViewBuilder private func remoteFacts(_ r: RemoteProject) -> some View {
    VStack(alignment: .leading, spacing: 11) {
      Text("GitHub repository").font(.headline)
      fact("Collection", r.source)
      if let lang = r.language { fact("Language", lang) }
      if r.archived { fact("GitHub status", "Archived") }
      if r.excluded {
        Text("Excluded by this collection’s sync rules.").font(.callout).foregroundStyle(.secondary)
      } else if r.source == "Starred", store.hasInventory,
        let destination = store.occupiedDestination(for: r)
      {
        Label("Clone destination occupied", systemImage: "exclamationmark.circle")
          .font(.callout.weight(.medium))
        Text((destination.path as NSString).abbreviatingWithTildeInPath)
          .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
      } else {
        let parent =
          r.source == "Mav9"
          ? store.root.appendingPathComponent("Mav9")
          : r.source == "Gaudi" ? store.root.appendingPathComponent("g-udi") : store.root
        Text("Clone into " + ((parent.path as NSString).abbreviatingWithTildeInPath) + "/")
          .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        Button {
          store.clone(r)
        } label: {
          Label("Clone repository", systemImage: "arrow.down.to.line")
        }
        .buttonStyle(.borderedProminent).disabled(store.busy || !store.hasInventory)
      }
    }
  }

  private func fact(_ label: String, _ value: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      Text(label).foregroundStyle(.secondary)
      Spacer(minLength: 4)
      Text(value).multilineTextAlignment(.trailing).textSelection(.enabled)
    }.font(.callout)
  }
}

private struct TagWrap: Layout {
  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    arrange(proposal.width ?? 250, subviews).0
  }
  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    let (_, points) = arrange(bounds.width, subviews)
    for (view, point) in zip(subviews, points) {
      view.place(
        at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y),
        proposal: ProposedViewSize(
          width: min(bounds.width, view.sizeThatFits(.unspecified).width), height: nil))
    }
  }
  private func arrange(_ width: CGFloat, _ subviews: Subviews) -> (CGSize, [CGPoint]) {
    var x: CGFloat = 0
    var y: CGFloat = 0
    var height: CGFloat = 0
    var points = [CGPoint]()
    for view in subviews {
      let size = view.sizeThatFits(
        ProposedViewSize(width: min(width, view.sizeThatFits(.unspecified).width), height: nil))
      if x > 0 && x + size.width > width {
        x = 0
        y += height + 5
        height = 0
      }
      points.append(CGPoint(x: x, y: y))
      x += size.width + 5
      height = max(height, size.height)
    }
    return (CGSize(width: width, height: y + height), points)
  }
}

private struct MetadataEditor: View {
  @ObservedObject var store: ShelfStore
  let project: LocalProject
  @State private var tags: String
  @State private var description: String
  @State private var error: String?
  @Environment(\.dismiss) private var dismiss
  init(store: ShelfStore, project: LocalProject, metadata: ProjectMetadata) {
    self.store = store
    self.project = project
    _tags = State(initialValue: metadata.tags.joined(separator: ", "))
    _description = State(initialValue: metadata.description)
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 13) {
      Text("Edit project details").font(.title2.bold())
      Text(project.name).foregroundStyle(.secondary)
      Text("Description").font(.headline)
      TextEditor(text: $description).font(.body).frame(height: 82).padding(4)
        .overlay(RoundedRectangle(cornerRadius: 5).stroke(.quaternary)).accessibilityLabel(
          "Description")
      Text("Tags").font(.headline)
      TextField("Separate tags with commas", text: $tags).textFieldStyle(.roundedBorder)
        .accessibilityLabel("Tags")
      if let error { Text(error).font(.caption).foregroundStyle(.red) }
      HStack {
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Save") {
          do {
            try store.save(
              ProjectMetadata(tags: tags.components(separatedBy: ","), description: description),
              for: project)
            dismiss()
          } catch { self.error = error.localizedDescription }
        }.keyboardShortcut(.defaultAction)
      }.padding(.top, 5)
    }.padding(22).frame(width: 440)
  }
}
