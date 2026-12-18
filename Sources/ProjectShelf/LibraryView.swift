import AppKit
import SwiftUI

private enum ShelfRoute: Hashable {
  case all, updates, missingStars
  case collection(String)
  case catalog(String)

  var title: String {
    switch self {
    case .all: return "All projects"
    case .updates: return "Upstream updates"
    case .missingStars: return "Missing stars"
    case .collection(let name): return name
    case .catalog(let name):
      return name == "Starred" ? "Starred repositories" : "\(name) repositories"
    }
  }

  var source: String? {
    switch self {
    case .missingStars: return "Starred"
    case .catalog(let source): return source
    default: return nil
    }
  }
}

private enum ShelfEntry: Identifiable {
  case local(LocalProject)
  case remote(RemoteProject)

  var id: String {
    switch self {
    case .local(let project): return "local|" + project.path
    case .remote(let repo): return "remote|" + repo.slug.lowercased()
    }
  }
}

private let shelfTeal = Color(
  nsColor: NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
      ? NSColor(red: 0.37, green: 0.79, blue: 0.69, alpha: 1)
      : NSColor(red: 0.06, green: 0.39, blue: 0.33, alpha: 1)
  })

struct LibraryView: View {
  @ObservedObject var store: ShelfStore

  @State private var route: ShelfRoute = .all
  @State private var selected: String?
  @State private var search = ""
  @State private var tag: String?
  @State private var showingInspector = true
  @State private var queuedFetch: [LocalProject] = []
  @State private var confirmFetch = false
  @State private var showsUpstreamDetails = false
  @State private var clonePreview: MissingStarsPreview?
  @State private var viewedCloneReport: CloneBatchReport?
  @State private var finderReview: FinderFillReview?
  @FocusState private var searchFocused: Bool

  private let sources = ["Starred", "Personal", "Mav9", "Gaudi"]

  var body: some View {
    let entries = filteredEntries
    let selectedEntry = entries.first { $0.id == selected }
    GeometryReader { geometry in
      let compact = geometry.size.width < 1100
      HStack(spacing: 0) {
        sidebar
          .frame(width: compact ? 176 : 202)
        Divider()
        VStack(spacing: 0) {
          heading(entries: entries, compact: compact)
          Divider()
          if entries.isEmpty {
            emptyState
            Spacer(minLength: 0)
          } else {
            HStack {
              Text("\(entries.count.formatted()) \(entries.count == 1 ? "project" : "projects")")
              Spacer()
              if route == .updates {
                Text("Update status")
              } else if route.source == nil {
                Text("Git status · cached")
                  .help(
                    "Compared with the last fetched Git references. Choose Check upstreams to refresh."
                  )
              } else {
                Text(route == .missingStars ? "Status" : "Local copy")
              }
            }
            .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            .padding(.horizontal, compact ? 18 : 22).padding(.top, 8).padding(.bottom, 3)
            entryList(entries)
          }
          Divider()
          statusBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .textBackgroundColor))
        if showingInspector {
          Divider()
          inspector(for: selectedEntry)
            .frame(width: compact ? 265 : 292)
            .frame(maxHeight: .infinity, alignment: .top)
        }
      }
    }
    .tint(shelfTeal)
    .toolbar {
      ToolbarItemGroup(placement: .primaryAction) {
        if route.source == nil { finderMenu(entries) }
        Button {
          store.scan()
        } label: {
          Label("Rescan folder", systemImage: "arrow.clockwise")
        }
        .disabled(store.busy)
        .help("Rescan the Projects folder (⌘R)")
        Button {
          showingInspector.toggle()
        } label: {
          Label(
            showingInspector ? "Hide inspector" : "Show inspector", systemImage: "sidebar.right")
        }
        .keyboardShortcut("i", modifiers: [.command, .option])
        .help(showingInspector ? "Hide inspector" : "Show inspector")
      }
    }
    .onChange(of: store.root) { _, _ in
      clonePreview = nil
      finderReview = nil
      viewedCloneReport = nil
      route = .all
      tag = nil
      search = ""
    }
    .onAppear { repairSelection(in: entries.map(\.id)) }
    .onChange(of: entries.map(\.id)) { _, keys in repairSelection(in: keys) }
    .sheet(item: $clonePreview) { preview in
      MissingStarsCloneReview(
        selection: MissingStarsSelection(preview.repositories),
        root: preview.root,
        isBusy: store.busy || preview.root != store.root,
        fillFinderOnSync: $store.fillFinderOnSync,
        onCancel: { clonePreview = nil },
        onClone: { selected in
          guard !store.busy, preview.root == store.root else { return }
          clonePreview = nil
          store.cloneSelectedStars(selected, in: preview.root)
        })
    }
    .sheet(item: $viewedCloneReport) { report in
      CloneBatchReportView(report: report)
    }
    .sheet(item: $finderReview) { review in
      VStack(alignment: .leading, spacing: 12) {
        Text("Fill missing Finder details?").font(.title2.weight(.semibold))
        Text(review.scope).font(.headline)
        Text(
          "Project Shelf adds one category tag to untagged folders and uses the GitHub description for empty Finder comments. Existing tags and comments are kept."
        )
        .fixedSize(horizontal: false, vertical: true)
        HStack {
          Spacer()
          Button("Cancel") { finderReview = nil }.keyboardShortcut(.cancelAction)
          Button("Fill missing details") {
            guard !store.busy, store.root == review.root else { return }
            finderReview = nil
            store.fillFinderDetails(review.projects)
          }
          .keyboardShortcut(.defaultAction)
          .disabled(store.busy || store.root != review.root)
        }.padding(.top, 5)
      }.padding(22).frame(width: 410)
    }
    .sheet(isPresented: $showsUpstreamDetails) {
      UpstreamRunDetailsView(store: store)
    }
    .confirmationDialog(
      "Check upstreams for \(queuedFetch.count) repositories?",
      isPresented: $confirmFetch,
      titleVisibility: .visible
    ) {
      Button("Check upstreams") {
        store.checkUpstreams(queuedFetch)
        queuedFetch = []
      }
      Button("Cancel", role: .cancel) { queuedFetch = [] }
    } message: {
      Text(
        "Fetch the latest Git references to compare these local copies. Your checked-out files stay in place."
      )
    }
  }

  private func finderMenu(_ entries: [ShelfEntry]) -> some View {
    let projects = entries.compactMap { entry -> LocalProject? in
      guard case .local(let project) = entry, store.canFillFinderDetails(project) else {
        return nil
      }
      return project
    }
    return Menu {
      Button("Fill missing details…") {
        let count = projects.count
        let unit = count == 1 ? "repository" : "repositories"
        let scope = "\(count.formatted()) \(unit) in \(route.title)"
        let filtered = !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || tag != nil
        finderReview = FinderFillReview(
          root: store.root, projects: projects, scope: scope + (filtered ? " (filtered)" : ""))
      }.disabled(!store.hasInventory || projects.isEmpty)
      Divider()
      Toggle("Fill on clone and sync", isOn: $store.fillFinderOnSync)
    } label: {
      Label("Finder details", systemImage: "tag")
    }
    .disabled(store.busy)
    .accessibilityLabel("Finder details")
    .help("Fill missing Finder tags and comments for the repositories shown")
  }

  private var sidebar: some View {
    let collections = Dictionary(grouping: store.locals, by: \.collection)
    let updates = store.locals.filter(needsUpstreamUpdate).count
    let missing =
      store.starredLoaded && store.hasInventory
      ? store.remotes.filter { $0.source == "Starred" && store.match($0) == nil }.count : nil
    return VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 10) {
        Image(systemName: "tray.2.fill")
          .font(.system(size: 18, weight: .semibold))
          .foregroundStyle(.white)
          .frame(width: 32, height: 32)
          .background(
            RoundedRectangle(cornerRadius: 8).fill(Color(red: 0.09, green: 0.39, blue: 0.34)))
        Text("Project Shelf").font(.system(size: 18, weight: .semibold))
      }
      .padding(.horizontal, 15).padding(.top, 19).padding(.bottom, 14)

      List(
        selection: Binding<ShelfRoute?>(
          get: { route },
          set: {
            if let next = $0, next != route {
              route = next
              search = ""
              tag = nil
            }
          })
      ) {
        Section("Library") {
          nav("All projects", "square.grid.2x2", .all, count: store.locals.count)
          nav("Upstream updates", "arrow.down.circle", .updates, count: updates)
          nav("Missing stars", "star", .missingStars, count: missing)
        }
        if !collections.isEmpty {
          Section("Collections") {
            ForEach(collections.keys.sorted(by: naturalOrder), id: \.self) { name in
              let projects = collections[name] ?? []
              let archive = !projects.isEmpty && projects.allSatisfy(\.isArchive)
              nav(name, archive ? "archivebox" : "folder", .collection(name), count: projects.count)
            }
          }
        }
        Section("Discover on GitHub") {
          ForEach(sources, id: \.self) { source in
            nav(source, sourceIcon(source), .catalog(source))
          }
        }
      }
      .listStyle(.sidebar)
      .scrollContentBackground(.hidden)
      Divider()
      Button {
        store.chooseFolder()
      } label: {
        HStack(spacing: 8) {
          Image(systemName: "folder").foregroundStyle(.secondary)
          VStack(alignment: .leading, spacing: 2) {
            Text("Projects folder").font(.caption).foregroundStyle(.secondary)
            Text((store.root.path as NSString).abbreviatingWithTildeInPath)
              .font(.callout).lineLimit(1).truncationMode(.middle)
          }
          Spacer(minLength: 2)
          Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain).disabled(store.busy)
      .help("Choose a projects folder")
      .padding(.horizontal, 14).frame(height: 56)
    }
    .background(Color(nsColor: .windowBackgroundColor))
  }

  private func nav(_ name: String, _ symbol: String, _ item: ShelfRoute, count: Int? = nil)
    -> some View
  {
    HStack(spacing: 8) {
      Image(systemName: symbol).frame(width: 16)
      Text(name).lineLimit(1).truncationMode(.tail)
      Spacer(minLength: 0)
      if let count {
        Text(count.formatted()).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
      }
    }
    .font(.system(size: 12))
    .padding(.vertical, 2)
    .tag(item)
    .help(name)
  }

  private func sourceIcon(_ source: String) -> String {
    switch source {
    case "Starred": return "star"
    case "Personal": return "person"
    default: return "building.2"
    }
  }

  private func heading(entries: [ShelfEntry], compact: Bool) -> some View {
    VStack(alignment: .leading, spacing: 13) {
      HStack(alignment: .center, spacing: 8) {
        Text(route.title)
          .font(.system(size: compact ? 25 : 29, weight: .semibold))
          .lineLimit(1).truncationMode(.middle).help(route.title)
        Spacer(minLength: 2)
        if route.source == "Starred" {
          Button {
            store.syncStars()
          } label: {
            Label("Sync stars", systemImage: "arrow.triangle.2.circlepath")
          }
          .buttonStyle(.borderedProminent)
          .disabled(store.busy)
          .help(
            "Load your latest GitHub stars and fast-forward main or master in eligible local checkouts. Review missing repositories before cloning."
          )
        } else if let source = route.source {
          Button {
            store.refreshCatalog(source)
          } label: {
            Label("Refresh", systemImage: "arrow.triangle.2.circlepath")
          }.disabled(store.busy)
            .help("Load \(source.lowercased()) repositories from GitHub")
        } else {
          Button {
            let projects: [LocalProject]
            if route == .updates {
              projects = store.locals.filter(canFetch)
            } else {
              projects = entries.compactMap {
                guard case .local(let p) = $0, canFetch(p) else { return nil }
                return p
              }
            }
            if projects.count == 1 {
              store.checkUpstreams(projects)
            } else if !projects.isEmpty {
              queuedFetch = projects
              confirmFetch = true
            }
          } label: {
            Label("Check upstreams", systemImage: "arrow.down.to.line")
          }
          .disabled(store.busy || !canCheck(entries))
          .help(
            route == .updates
              ? "Fetch upstream references for all eligible local repositories"
              : "Fetch upstream references for the repositories in this list")
        }
      }
      HStack(spacing: 8) {
        HStack(spacing: 6) {
          Button {
            searchFocused = true
          } label: {
            Image(systemName: "magnifyingglass")
          }
          .buttonStyle(.plain).foregroundStyle(.secondary)
          .keyboardShortcut("f", modifiers: [.command]).accessibilityLabel("Find a project")
          TextField("Search projects", text: $search)
            .textFieldStyle(.plain).focused($searchFocused)
            .onExitCommand {
              search = ""
              searchFocused = false
            }
          if !search.isEmpty {
            Button {
              search = ""
              searchFocused = true
            } label: {
              Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }.buttonStyle(.plain).accessibilityLabel("Clear search")
          }
        }
        .padding(.horizontal, 9).frame(height: 28)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(
          RoundedRectangle(cornerRadius: 6).strokeBorder(
            searchFocused ? shelfTeal : Color(nsColor: .separatorColor)))
        if route.source == nil {
          Menu {
            Button("All tags") { tag = nil }
            Divider()
            ForEach(availableTags, id: \.self) { value in
              Button {
                tag = value
              } label: {
                if value == tag { Label(value, systemImage: "checkmark") } else { Text(value) }
              }
            }
          } label: {
            Label(tag ?? "Tags", systemImage: tag == nil ? "tag" : "tag.fill")
              .lineLimit(1).truncationMode(.tail)
          }
          .fixedSize(horizontal: tag == nil, vertical: true)
          .frame(maxWidth: tag == nil ? nil : 155)
          .help(tag.map { "Showing projects tagged \($0)" } ?? "Filter by tag")
        }
      }
      if route == .missingStars {
        missingStarsActions
      }
      if route == .updates {
        if let run = store.upstreamRun {
          UpstreamRunPanel(run: run, onStop: store.stopChecking) { showsUpstreamDetails = true }
        }
        if store.upstreamRun?.isRunning != true {
          let candidates = entries.compactMap { entry -> LocalProject? in
            if case .local(let p) = entry { return p }
            return nil
          }
          if !candidates.isEmpty { branchActions(candidates) }
        }
      }
    }
    .padding(.horizontal, compact ? 16 : 22)
    .padding(.top, 16).padding(.bottom, 14)
  }

  private func branchActions(_ candidates: [LocalProject]) -> some View {
    let queue = store.branchQueue(candidates)
    let ready = queue.ready.count
    let retry = queue.retry.count
    let skipped = queue.skipped.count
    let summary = [
      ready > 0 ? "\(ready.formatted()) ready" : nil,
      retry > 0 ? "\(retry.formatted()) to retry" : nil,
      skipped > 0 ? "\(skipped.formatted()) will skip" : nil,
    ].compactMap { $0 }.joined(separator: " · ")
    let controls = HStack(spacing: 6) {
      if retry > 0 {
        Button(retry == 1 ? "Retry 1 branch" : "Retry \(retry.formatted()) branches") {
          store.retryFailedUpdates(queue.retry)
        }
        .help("Retry the previously failed branches in this list")
      }
      if ready > 0 {
        Button(ready == 1 ? "Sync 1 branch" : "Sync \(ready.formatted()) branches") {
          store.updateEligible(candidates)
        }
        .buttonStyle(.borderedProminent)
        .help("Fetch and fast-forward the ready primary branches in this list")
      }
    }
    .fixedSize()
    .disabled(store.busy || !store.hasInventory)
    return ViewThatFits(in: .horizontal) {
      HStack {
        Text(summary).fixedSize()
        Spacer(minLength: 4)
        controls
      }
      VStack(alignment: .leading, spacing: 6) {
        Text(summary)
        controls
      }
    }.font(.callout)
  }

  @ViewBuilder
  private var missingStarsActions: some View {
    if let progress = store.cloneProgress {
      CloneBatchProgressView(progress: progress, onStop: store.stopChecking)
      if !progress.finderWarnings.isEmpty {
        Label(
          CloneBatchReport.finderWarningCount(progress.finderWarnings.count), systemImage: "tag"
        )
        .font(.caption).foregroundStyle(.secondary)
        .help(progress.finderWarnings.joined(separator: "\n"))
      }
    } else {
      if let report = store.lastCloneReport, report.root == store.root {
        HStack(spacing: 8) {
          Image(
            systemName: report.issue != nil || !report.failures.isEmpty
              ? "exclamationmark.circle"
              : report.unstarted.isEmpty ? "checkmark.circle" : "pause.circle"
          )
          .foregroundStyle(
            report.issue != nil || !report.failures.isEmpty ? Color.orange : shelfTeal
          )
          .accessibilityHidden(true)
          Text(report.summary).font(.callout.weight(.medium))
            .fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: 3)
          Button("View results…") { viewedCloneReport = report }
            .fixedSize()
        }
      }
      if store.hasInventory, store.starredLoaded {
        let eligible = store.eligibleMissingStars
        if !eligible.isEmpty {
          HStack(spacing: 6) {
            Image(systemName: "star").foregroundStyle(shelfTeal)
            Text("\(eligible.count.formatted()) eligible across all missing stars").font(.callout)
            Spacer(minLength: 3)
            Button("Review & clone…") {
              guard !store.busy else { return }
              clonePreview = MissingStarsPreview(repositories: eligible, root: store.root)
            }
            .disabled(store.busy)
            .help(
              "Choose from every eligible missing star, including repositories outside this search")
          }
        }
      }
    }
  }

  private func canCheck(_ entries: [ShelfEntry]) -> Bool {
    if route == .updates { return store.locals.contains(where: canFetch) }
    return entries.contains {
      if case .local(let p) = $0 { return canFetch(p) }
      return false
    }
  }

  private func canFetch(_ project: LocalProject) -> Bool {
    project.canFetch && !store.isLocalOnly(project)
  }

  private func entryList(_ entries: [ShelfEntry]) -> some View {
    let run = route == .updates ? store.upstreamRun : nil
    let active = Set(run?.active.map(\.path) ?? [])
    let results = Dictionary(
      (run?.results ?? []).map { ($0.path, $0) }, uniquingKeysWith: { _, latest in latest })
    return List(selection: $selected) {
      ForEach(entries) { entry in
        switch entry {
        case .local(let p):
          let status = localStatus(p, active: active.contains(p.path), result: results[p.path])
          LibraryRow(
            name: p.name, context: p.githubSlug ?? p.collection,
            details: status.reason == nil
              ? store.meta(p).tags.prefix(2).joined(separator: " · ") : "",
            symbol: p.isArchive ? "archivebox" : p.isGit ? "book.closed" : "folder",
            status: status.label, color: status.color, statusHelp: status.reason,
            feedback: status.reason
          )
          .tag(entry.id)
        case .remote(let remote):
          let status = remoteStatus(remote)
          LibraryRow(
            name: remote.slug.split(separator: "/").last.map(String.init) ?? remote.slug,
            context: remote.slug, details: status.reason ?? remote.language ?? "",
            symbol: "book.closed",
            status: status.label, color: status.color, statusHelp: status.reason
          )
          .tag(entry.id)
        }
      }
    }
    .listStyle(.inset)
    .accessibilityLabel(route.title)
  }

  private func localStatus(_ project: LocalProject, active: Bool, result: UpstreamResult?) -> (
    label: String, color: Color, reason: String?
  ) {
    if store.isLocalOnly(project) { return ("Local only", .secondary, nil) }
    if route == .updates {
      if active { return ("In progress", shelfTeal, nil) }
      if let failure = store.syncFailure(for: project) {
        if let reason = project.updateSkipReason {
          return ("Will skip", .orange, reason + "\nLast sync failed: " + failure)
        }
        return ("Failed", .red, failure)
      }
      if let result, result.status == .skipped {
        return (result.status.displayLabel, result.status.displayColor, result.reason)
      }
      if let reason = project.updateSkipReason { return ("Will skip", .orange, reason) }
      if let result, result.status != .failed {
        return (
          result.status.displayLabel, result.status.displayColor,
          result.reason ?? project.statusLabel
        )
      }
    }
    return (project.statusLabel, statusColor(project.statusKind), nil)
  }

  private func remoteStatus(_ repo: RemoteProject) -> (label: String, color: Color, reason: String?)
  {
    if !store.hasInventory { return ("Awaiting scan", .secondary, nil) }
    let local = store.match(repo)
    var originDetail: String?
    if repo.source == "Starred", let local, local.githubSlug?.lowercased() != repo.id {
      originDetail = local.githubSlug.map { "Local origin " + $0 } ?? "GitHub origin unavailable"
    }
    if repo.source == "Starred", let run = store.cloneProgress,
      run.activeSlug?.lowercased() == repo.id
    {
      return (run.updatingExisting ? "Syncing" : "Cloning", shelfTeal, originDetail)
    }
    if let local, store.isLocalOnly(local) {
      return ("Local only", .secondary, originDetail)
    }
    if local != nil {
      return (originDetail == nil ? "On this Mac" : "Local checkout", shelfTeal, originDetail)
    }
    if route == .missingStars {
      if let run = store.cloneProgress, run.selectedIDs.contains(repo.id) {
        if let reason = run.failures[repo.id] { return ("Failed", .orange, reason) }
        if run.stopRequested { return ("Not started", .secondary, nil) }
        if run.isReconciling { return ("Checking", .secondary, nil) }
        return ("Queued", .secondary, nil)
      }
      if let report = store.lastCloneReport, report.root == store.root,
        let reason = report.failureReasons[repo.id]
      {
        return ("Failed", .orange, reason)
      }
    }
    if repo.excluded { return ("Excluded", .secondary, nil) }
    if repo.source == "Starred", let destination = store.occupiedDestination(for: repo) {
      return (
        "Folder occupied", .orange, (destination.path as NSString).abbreviatingWithTildeInPath
      )
    }
    return ("Missing locally", .secondary, nil)
  }

  @ViewBuilder
  private func inspector(for entry: ShelfEntry?) -> some View {
    switch entry {
    case .some(.local(let p)):
      InspectorView(store: store, local: p, remote: store.remote(for: p))
    case .some(.remote(let r)):
      InspectorView(store: store, local: store.match(r), remote: r)
    case .none:
      InspectorView(store: store, local: nil, remote: nil)
    }
  }

  private var availableTags: [String] {
    Set(localScope.flatMap { store.meta($0).tags }).sorted(by: naturalOrder)
  }

  private var localScope: [LocalProject] {
    switch route {
    case .collection(let name): return store.locals.filter { $0.collection == name }
    case .updates: return store.locals.filter(needsUpstreamUpdate)
    case .all: return store.locals
    default: return []
    }
  }

  private func needsUpstreamUpdate(_ p: LocalProject) -> Bool {
    !p.isArchive && !p.isLinkedCheckout && !store.isLocalOnly(p)
      && (p.behind > 0 || p.missingLocalBranch)
  }

  private var filteredEntries: [ShelfEntry] {
    let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
    if let source = route.source {
      let matching = store.remotes.filter { remote in
        guard remote.source == source,
          route != .missingStars || (store.hasInventory && store.match(remote) == nil)
        else { return false }
        guard !query.isEmpty else { return true }
        let localOrigin = source == "Starred" ? store.match(remote)?.githubSlug : nil
        return
          ([remote.slug, remote.description, remote.language ?? "", localOrigin ?? ""]
          + remote.topics)
          .contains { $0.localizedCaseInsensitiveContains(query) }
      }
      if route == .missingStars {
        let prioritized = matching.filter { !$0.excluded } + matching.filter(\.excluded)
        return prioritized.map(ShelfEntry.remote)
      }
      if source == "Starred" { return matching.map(ShelfEntry.remote) }
      return matching.sorted { naturalOrder($0.slug, $1.slug) }.map(ShelfEntry.remote)
    }
    return localScope.filter { p in
      if tag == nil && query.isEmpty { return true }
      let metadata = store.meta(p)
      if let tag, !metadata.tags.contains(tag) { return false }
      if query.isEmpty { return true }
      return ([p.name, p.path, p.githubSlug ?? "", metadata.description] + metadata.tags)
        .contains { $0.localizedCaseInsensitiveContains(query) }
    }.sorted { lhs, rhs in
      lhs.name == rhs.name ? naturalOrder(lhs.path, rhs.path) : naturalOrder(lhs.name, rhs.name)
    }.map(ShelfEntry.local)
  }

  private var emptyState: some View {
    let content: (String, String, String)
    if !search.isEmpty || tag != nil {
      content = (
        "magnifyingglass", "No matching projects", "Try a different search or clear your filters."
      )
    } else if let source = route.source {
      let loaded = source == "Starred" ? store.starredLoaded : store.lastRemoteCheck[source] != nil
      if !loaded && source == "Starred" {
        content = (
          "star", "Sync your starred repositories",
          "Sync stars loads your GitHub stars and updates main or master in existing eligible checkouts. New repositories appear in Missing stars for review."
        )
      } else if !loaded {
        content = (
          "icloud.and.arrow.down", "Load \(source.lowercased()) repositories",
          "Refresh this view to read the list from GitHub."
        )
      } else if route == .missingStars && !store.hasInventory {
        content = (
          "folder", "Scan your local library",
          "Rescan the Projects folder to compare your local copies with your saved stars."
        )
      } else if route == .missingStars {
        content = (
          "star", "No missing stars",
          "Every saved star matches a local checkout by remote or destination folder."
        )
      } else {
        content = (
          "book.closed", "No repositories", "GitHub returned an empty list for this collection."
        )
      }
    } else if store.busy && store.locals.isEmpty {
      content = (
        "folder", "Reading your projects",
        "The library will appear here as soon as the scan finishes."
      )
    } else if route == .updates && store.upstreamRun?.isRunning == true {
      content = (
        "arrow.triangle.2.circlepath", "No pending updates in the list",
        "Active repositories and their results are shown above."
      )
    } else if route == .updates {
      content = (
        "checkmark.circle", "No known upstream updates",
        "Check upstreams to compare with the latest remote references."
      )
    } else {
      content = (
        "folder", "No projects found", "Choose your Projects folder in the sidebar, then rescan."
      )
    }
    return VStack(spacing: 9) {
      Image(systemName: content.0).font(.system(size: 28, weight: .light)).foregroundStyle(
        shelfTeal)
      Text(content.1).font(.title3.weight(.semibold))
      Text(content.2).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
      if let source = route.source, source != "Starred", store.lastRemoteCheck[source] == nil,
        search.isEmpty
      {
        Button("Load repositories") {
          store.refreshCatalog(source)
        }
        .buttonStyle(.borderedProminent).disabled(store.busy).padding(.top, 3)
      } else if route == .missingStars && !store.hasInventory && !store.busy {
        Button("Rescan folder") { store.scan() }.padding(.top, 3)
      } else if !search.isEmpty || tag != nil {
        Button("Clear filters") {
          search = ""
          tag = nil
        }.padding(.top, 3)
      }
    }
    .frame(maxWidth: .infinity)
    .padding(.horizontal, 25).padding(.top, 64)
  }

  private var statusBar: some View {
    HStack(spacing: 7) {
      if store.busy && !showsInlineProgress {
        ProgressView().controlSize(.small)
      } else {
        Image(systemName: "clock").accessibilityHidden(true)
      }
      Text(statusText).lineLimit(1).truncationMode(.tail)
      Spacer(minLength: 0)
      if route.source == "Starred", let run = store.upstreamRun, run.title == "Syncing stars",
        run.isRunning || run.issue != nil
          || run.results.contains(where: { $0.status == .skipped || $0.status == .failed })
      {
        Button("Upstream updates") {
          route = .updates
          search = ""
          tag = nil
        }
        .controlSize(.small).help("Open live upstream progress and results for this star sync")
      }
      if store.canStopChecking && !showsInlineProgress {
        Button("Stop") { store.stopChecking() }.controlSize(.small)
          .disabled(
            store.cloneProgress?.stopRequested == true
              || store.upstreamRun?.isRunning == true && store.upstreamRun?.stopRequested == true
          )
          .help("Stop after the repositories in progress finish")
      }
    }
    .font(.caption).foregroundStyle(.secondary).help(statusText)
    .padding(.horizontal, 16).frame(height: 31)
  }

  private var showsInlineProgress: Bool {
    (route == .missingStars && store.cloneProgress != nil)
      || (route == .updates && store.upstreamRun?.isRunning == true)
  }

  private var statusText: String {
    if store.busy && !showsInlineProgress {
      return store.activity.isEmpty ? "Working…" : store.activity
    }
    if let source = route.source {
      let freshness = store.lastRemoteCheck[source].map {
        "GitHub refreshed \($0.formatted(date: .abbreviated, time: .shortened))"
      }
      if source == "Starred", let summary = store.lastStarSyncSummary {
        return [summary, freshness].compactMap { $0 }.joined(separator: " · ")
      }
      return freshness ?? "GitHub catalog"
    }
    if route != .updates || store.upstreamRun == nil {
      if !store.activity.isEmpty { return store.activity }
    }
    if let scanned = store.lastScan {
      return "Folder scanned \(scanned.formatted(date: .abbreviated, time: .shortened))"
    }
    return "Local library"
  }

  private func repairSelection(in keys: [String]) {
    if let selected, keys.contains(selected) { return }
    selected = keys.first
  }

  private func naturalOrder(_ lhs: String, _ rhs: String) -> Bool {
    lhs.localizedStandardCompare(rhs) == .orderedAscending
  }

  private func statusColor(_ kind: StatusKind) -> Color {
    switch kind {
    case .neutral: return .secondary
    case .good: return shelfTeal
    case .warning: return .orange
    case .changed: return .blue
    }
  }
}

private struct MissingStarsPreview: Identifiable {
  let id = UUID()
  let repositories: [RemoteProject]
  let root: URL
}

private struct FinderFillReview: Identifiable {
  let id = UUID()
  let root: URL
  let projects: [LocalProject]
  let scope: String
}

private struct LibraryRow: View {
  let name: String
  let context: String
  let details: String
  let symbol: String
  let status: String
  let color: Color
  var statusHelp: String? = nil
  var feedback: String? = nil

  var body: some View {
    HStack(spacing: 11) {
      Image(systemName: symbol)
        .font(.system(size: 14, weight: .medium))
        .foregroundStyle(.secondary)
        .frame(width: 24)
      VStack(alignment: .leading, spacing: 4) {
        Text(name).font(.system(size: 13, weight: .semibold))
          .lineLimit(1).truncationMode(.middle)
        Text(details.isEmpty ? context : context + "   ·   " + details)
          .font(.caption).foregroundStyle(.secondary)
          .lineLimit(1).truncationMode(.tail)
        if let feedback {
          Text(feedback.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? feedback)
            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
      }
      Spacer(minLength: 4)
      HStack(spacing: 4) {
        Circle().fill(color).frame(width: 5, height: 5)
        Text(status).font(.caption).foregroundStyle(.secondary)
      }
      .fixedSize(horizontal: true, vertical: false)
    }
    .padding(.vertical, 6)
    .contentShape(Rectangle())
    .accessibilityElement(children: .combine)
    .help(statusHelp ?? status)
  }
}
