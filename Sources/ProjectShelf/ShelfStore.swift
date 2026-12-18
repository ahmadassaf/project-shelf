import AppKit
import SwiftUI

@MainActor
final class ShelfStore: ObservableObject {
  @Published private(set) var locals: [LocalProject] = []
  @Published private(set) var remotes: [RemoteProject] = []
  @Published private(set) var lastRemoteCheck: [String: Date] = [:]
  @Published private(set) var root: URL
  @Published private(set) var lastScan: Date?
  @Published private(set) var busy = false
  @Published private(set) var activity = "Ready"
  @Published var message: String?
  @Published private(set) var cloneProgress: CloneBatchProgress?
  @Published private(set) var lastCloneReport: CloneBatchReport?
  @Published private(set) var lastStarSyncSummary: String?
  @Published private(set) var upstreamRun: UpstreamRun?
  @Published var fillFinderOnSync: Bool {
    didSet { preferences?.set(fillFinderOnSync, forKey: "fillFinderOnSync") }
  }
  private let preferences: UserDefaults?
  private let finderLookup: (String) throws -> RemoteProject
  private let finderWriter: (ProjectMetadata, LocalProject) throws -> LocalProject

  private var finderSync: FinderSync {
    FinderSync(
      catalog: remoteIndex, localOnly: data.localOnlyCheckouts ?? [], lookup: finderLookup,
      write: finderWriter)
  }

  var eligibleMissingStars: [RemoteProject] {
    guard hasInventory, starredLoaded else { return [] }
    return MissingStarsSelection.eligible(in: remotes) { match($0) != nil }
      .filter { occupiedDestination(for: $0) == nil }
  }

  private var data = CatalogData()
  @Published private var upstreamFailures: [String: UpstreamFailure] = [:]
  private var localIndex: [String: LocalProject] = [:]
  private var occupiedStarPaths: [String: URL] = [:]
  private var destinationIDs: [String: String] = [:]
  private var gitDirectories: [String: LocalProject] = [:]
  private var remoteIndex: [String: RemoteProject] = [:]
  private var suggestedTags: [String: [String]] = [:]
  private var writeBlocked = false
  private let dataURL: URL
  private var checking: Task<Void, Never>?
  var canStopChecking: Bool { checking != nil }
  var starredLoaded: Bool { lastRemoteCheck["Starred"] != nil }
  @Published private(set) var hasInventory = false
  private var started = false
  private let snapshotURL: URL

  convenience init() {
    let fm = FileManager.default
    let defaultRoot = fm.homeDirectoryForCurrentUser.appendingPathComponent("Projects")
    let directory = UserDefaults.standard.url(forKey: "projectsDirectory") ?? defaultRoot
    let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    let cache = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    self.init(
      root: directory, dataURL: support.appendingPathComponent("Project Shelf/Library.json"),
      snapshotURL: cache.appendingPathComponent("Project Shelf/Inventory.json"),
      preferences: .standard)
  }

  init(
    root: URL, dataURL: URL, snapshotURL: URL, preferences: UserDefaults? = nil,
    finderLookup: @escaping (String) throws -> RemoteProject = { try GitHub.details(for: $0) },
    finderWriter: @escaping (ProjectMetadata, LocalProject) throws -> LocalProject = FinderMetadata
      .fillMissing
  ) {
    self.root = root
    self.dataURL = dataURL
    self.snapshotURL = snapshotURL
    self.preferences = preferences
    fillFinderOnSync = preferences?.object(forKey: "fillFinderOnSync") as? Bool ?? true
    self.finderLookup = finderLookup
    self.finderWriter = finderWriter
    do {
      data = try CatalogData.read(at: dataURL)
      upstreamFailures = data.upstreamFailures ?? [:]
    } catch {
      writeBlocked = true
      message =
        "Your saved library could not be read. The original file is preserved at \(dataURL.path). \(error.localizedDescription)"
    }
    indexRemotes()
    if let bytes = try? Data(contentsOf: snapshotURL),
      let snapshot = try? JSONDecoder().decode(InventorySnapshot.self, from: bytes),
      snapshot.root == root.path
    {
      setLocals(snapshot.projects)
      lastScan = snapshot.date
    }
  }

  func start() {
    guard !started else { return }
    started = true
    scan()
  }

  private func commit(_ change: (inout CatalogData) -> Void) throws {
    guard !writeBlocked else {
      throw ShelfError("Recover your Library.json before saving changes.")
    }
    data = try CatalogData.update(at: dataURL, change)
    if lastRemoteCheck != data.catalogDates { indexRemotes() }
    objectWillChange.send()
  }

  private func indexRemotes() {
    lastRemoteCheck = data.catalogDates
    remotes = ["Starred", "Personal", "Mav9", "Gaudi"].flatMap { data.catalogs[$0] ?? [] }
    remoteIndex = Dictionary(remotes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    suggestedTags = remoteIndex.mapValues { TagSuggestions.tags(for: $0) }
    indexStarDestinations()
  }

  private func indexStarDestinations() {
    occupiedStarPaths = GitHub.occupiedStarDestinations(data.catalogs["Starred"] ?? [], in: root)
    destinationIDs = occupiedStarPaths.compactMapValues {
      try? LocalEngine.directoryIdentity(at: $0)
    }
  }

  func occupiedDestination(for remote: RemoteProject) -> URL? {
    guard remote.source == "Starred", match(remote) == nil else { return nil }
    return occupiedStarPaths[remote.id]
  }

  private func setLocals(_ projects: [LocalProject]) {
    locals = projects
    localIndex = Dictionary(
      projects.compactMap { p in p.githubSlug.map { ($0.lowercased(), p) } },
      uniquingKeysWith: { first, next in
        if first.isArchive != next.isArchive { return first.isArchive ? next : first }
        return first.isLinkedCheckout ? next : first
      })
    gitDirectories = Dictionary(
      projects.filter(\.isGit).compactMap { row in row.directoryIdentity.map { ($0, row) } },
      uniquingKeysWith: { first, _ in first })
  }

  func match(_ remote: RemoteProject) -> LocalProject? {
    let exact = localIndex[remote.id]
    if let exact, !exact.isArchive, !exact.isLinkedCheckout { return exact }
    if remote.source == "Starred", let id = destinationIDs[remote.id],
      let folder = gitDirectories[id]
    {
      return folder
    }
    return exact
  }
  func remote(for p: LocalProject) -> RemoteProject? {
    p.githubSlug.flatMap { remoteIndex[$0.lowercased()] }
  }
  func checkedAt(_ p: LocalProject) -> Date? { data.fetched[p.upstreamKey] }
  func syncFailure(for project: LocalProject) -> String? {
    upstreamFailures[project.upstreamKey]?.reason
  }

  func isLocalOnly(_ project: LocalProject) -> Bool {
    data.localOnlyCheckouts?.contains(project.checkoutKey) == true
  }

  func setLocalOnly(_ enabled: Bool, for project: LocalProject) {
    guard !busy else { return }
    do {
      try commit { data in
        var keys = data.localOnlyCheckouts ?? []
        if enabled { keys.insert(project.checkoutKey) } else { keys.remove(project.checkoutKey) }
        data.localOnlyCheckouts = keys
      }
    } catch { message = error.localizedDescription }
  }

  func branchQueue(_ candidates: [LocalProject]) -> BranchQueue {
    var queue = BranchQueue()
    for project in candidates {
      if isLocalOnly(project) || !project.canUpdate {
        queue.skipped.append(project)
      } else if syncFailure(for: project) != nil {
        queue.retry.append(project)
      } else {
        queue.ready.append(project)
      }
    }
    return queue
  }
  func meta(_ p: LocalProject) -> ProjectMetadata {
    if let saved = data.metadata[p.metadataKey] { return saved }
    let remote = remote(for: p)
    return ProjectMetadata(
      tags: p.finderTags.isEmpty ? (remote.flatMap { suggestedTags[$0.id] } ?? []) : p.finderTags,
      description: p.finderDescription.isEmpty ? (remote?.description ?? "") : p.finderDescription)
  }
  func save(_ metadata: ProjectMetadata, for project: LocalProject) throws {
    try commit { $0.metadata[project.metadataKey] = metadata }
    activity = "Saved details for \(project.name)"
  }

  func chooseFolder() {
    guard !busy else { return }
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    panel.prompt = "Use as Library"
    panel.directoryURL = root
    guard panel.runModal() == .OK, let chosen = panel.url else { return }
    root = chosen.standardizedFileURL
    UserDefaults.standard.set(root, forKey: "projectsDirectory")
    lastScan = nil
    upstreamRun = nil
    lastStarSyncSummary = nil
    hasInventory = false
    setLocals([])
    scan()
  }

  private func perform(_ initial: String, _ work: @escaping () async throws -> String) {
    guard !busy else { return }
    busy = true
    activity = initial
    Task {
      defer { busy = false }
      do { activity = try await work() } catch {
        activity = "Couldn’t finish · \(initial)"
        message = error.localizedDescription
      }
    }
  }

  private func readLibrary(keepingInventory: Bool = false) async throws {
    if !keepingInventory { hasInventory = false }
    let directory = root
    let results = try await Task.detached(priority: .userInitiated) {
      try LocalEngine.scan(root: directory) { count in
        guard count.isMultiple(of: 25) else { return }
        DispatchQueue.main.async { [weak self] in
          guard let self, self.busy else { return }
          self.activity = "Scanning library · \(count) items"
        }
      }
    }.value
    setLocals(results)
    indexStarDestinations()
    let date = Date()
    lastScan = date
    hasInventory = true
    // The inventory is disposable. Always rescan on launch, even when a previous scan can be displayed.
    let snapshot = InventorySnapshot(root: directory.path, date: date, projects: results)
    let cache = snapshotURL
    await Task.detached(priority: .utility) {
      try? FileManager.default.createDirectory(
        at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? JSONEncoder().encode(snapshot).write(to: cache, options: .atomic)
    }.value
  }

  func scan() {
    perform("Scanning library…") {
      try await self.readLibrary()
      return "Scanned \(self.locals.count) projects"
    }
  }

  func canFillFinderDetails(_ project: LocalProject) -> Bool {
    finderSync.canFill(project)
  }

  func fillFinderDetails(_ projects: [LocalProject]) {
    guard hasInventory, !busy else { return }
    let sync = finderSync
    let selected = Set(projects.map(\.checkoutKey))
    let targets = locals.filter { selected.contains($0.checkoutKey) && sync.canFill($0) }
    guard !targets.isEmpty else { return }
    perform("Filling Finder details…") {
      var tags = 0
      var comments = 0
      var warnings: [String] = []
      for (index, project) in targets.enumerated() {
        self.activity = "Finder · \(index + 1) of \(targets.count) · \(project.name)"
        let result = await Task.detached(priority: .userInitiated) {
          sync.fill(project, source: .github)
        }.value
        if let warning = result.warning { warnings.append(warning) }
        if project.finderTags.isEmpty && !result.row.finderTags.isEmpty { tags += 1 }
        if project.finderDescription.isEmpty && !result.row.finderDescription.isEmpty {
          comments += 1
        }
        self.replace([result.row])
      }
      let commentCount = comments == 1 ? "1 comment added" : "\(comments) comments added"
      let summary = "Finder · \(tags) tagged · \(commentCount)"
      var lines = [summary] + warnings.prefix(3).map { String($0.prefix(300)) }
      if warnings.count > 3 { lines.append("Additional warnings · \(warnings.count - 3)") }
      if warnings.contains(where: { $0.contains("-1743") }) {
        lines.append(
          "Allow Project Shelf to control Finder in System Settings → Privacy & Security → Automation, then try again."
        )
      }
      self.message = lines.joined(separator: "\n\n")
      return summary
    }
  }

  private func loadCatalog(_ source: String, using run: @escaping GitHub.Runner = Shell.run)
    async throws
  {
    let projects = try await Task.detached { try GitHub.load(source, using: run) }.value
    try commit {
      $0.catalogs[source] = projects
      $0.catalogDates[source] = Date()
    }
  }

  func refreshCatalog(_ source: String) {
    perform("Reading \(source.lowercased()) repositories from GitHub…") {
      try await self.loadCatalog(source)
      let projects = self.data.catalogs[source] ?? []
      return "Refreshed \(source.lowercased()) · \(projects.count) repositories"
    }
  }

  func syncStars(using run: @escaping GitHub.Runner = Shell.run) {
    guard !busy else { return }
    lastStarSyncSummary = nil
    beginUpstreams(
      "Syncing stars", preparation: "Reading starred repositories from GitHub…", starred: true
    ) {
      try await self.loadCatalog("Starred", using: run)
      try Task.checkCancellation()
      self.upstreamRun?.preparation = "Scanning the local library…"
      try await self.readLibrary(keepingInventory: self.hasInventory)
      try Task.checkCancellation()
      var seen = Set<String>()
      var copies: [LocalProject] = []
      var skipped: [UpstreamResult] = []
      for repo in self.data.catalogs["Starred"] ?? [] {
        let local = self.match(repo)
        let reason: String
        if repo.archived {
          reason = "Archived on GitHub."
        } else if repo.excluded {
          reason = "Excluded by the starred collection’s sync rules."
        } else if let local {
          if local.isArchive || local.isLinkedCheckout {
            reason =
              local.isArchive ? "Local archive is read-only." : "Linked checkout is read-only."
          } else if seen.insert(local.path).inserted {
            copies.append(local)
            continue
          } else {
            reason = "This checkout is already included in this sync."
          }
        } else if self.occupiedDestination(for: repo) != nil {
          reason = "The destination exists without an indexed Git checkout."
        } else {
          reason = "No local copy. Available in Missing stars."
        }
        let name = repo.slug.split(separator: "/").last.map(String.init) ?? repo.slug
        skipped.append(
          UpstreamResult(
            name: repo.slug, path: local?.path ?? self.root.appendingPathComponent(name).path,
            status: .skipped, reason: reason))
      }
      await self.processBatch(copies, skipped: skipped, fromStars: true) { project in
        try LocalEngine.update(project) ? .updated : .current
      }
    }
  }

  func clone(_ remote: RemoteProject) {
    if remote.source == "Starred" {
      if let existing = match(remote) {
        update(existing)
      } else {
        cloneSelectedStars([remote], in: root)
      }
      return
    }
    guard hasInventory, match(remote) == nil else { return }
    let directory = root
    let sync = fillFinderOnSync ? finderSync : nil
    perform("Cloning \(remote.slug)…") {
      let url = try await Task.detached { try GitHub.clone(remote, root: directory) }.value
      if let sync {
        let warning = await Task.detached {
          sync.fill(LocalEngine.publishedClone(at: url, repo: remote)).warning
        }.value
        if let warning { self.message = "Cloned \(remote.slug).\n\n" + warning }
      }
      self.activity = "Cloned \(url.lastPathComponent) · rescanning library…"
      try await self.readLibrary()
      return "Cloned \(remote.slug)"
    }
  }

  func cloneSelectedStars(
    _ selected: [RemoteProject], in reviewedRoot: URL,
    using run: @escaping GitHub.Runner = Shell.run
  ) {
    guard !busy, !selected.isEmpty else { return }
    let directory = root
    guard directory == reviewedRoot, hasInventory, starredLoaded else {
      message = "The library changed. Review Missing stars again before cloning."
      return
    }

    let ids = Set(selected.map(\.id))
    let queue = MissingStarsSelection.eligible(in: remotes, hasLocal: { _ in false })
      .filter { ids.contains($0.id) }
    guard queue.count == ids.count else {
      message =
        "Some selected repositories are no longer eligible. Reopen the review to see the current list."
      return
    }

    lastCloneReport = nil
    cloneProgress = CloneBatchProgress(selectedIDs: ids)
    busy = true
    activity = "Checking local copies for \(queue.count) selected repositories…"
    checking = Task {
      defer {
        checking = nil
        cloneProgress = nil
        busy = false
      }
      var report = CloneBatchReport(root: directory, total: queue.count)
      let localOnly = data.localOnlyCheckouts ?? []
      let sync = fillFinderOnSync ? finderSync : nil
      let worker = Task.detached(priority: .userInitiated) {
        try GitHub.cloneStars(
          queue, root: directory, localOnlyCheckouts: localOnly, isStopped: { Task.isCancelled },
          progress: { index, total, repo in
            DispatchQueue.main.sync {
              self.cloneProgress?.activeSlug = repo.slug
              self.cloneProgress?.updatingExisting = false
              self.activity = "Cloning \(index) of \(total) · \(repo.slug)"
            }
          },
          updating: { repo in
            DispatchQueue.main.sync {
              self.cloneProgress?.updatingExisting = true
              self.activity = "Syncing existing checkout · \(repo.slug)"
            }
          },
          finished: { repo, outcome in
            // Inspect only the newly published checkout, off the main thread. Deliver each
            // outcome before the worker starts the next repository or returns its final report.
            let local = outcome.map { result in
              switch result {
              case .cloned(let url): return LocalEngine.publishedClone(at: url, repo: repo)
              case .updated(let row): return row
              }
            }
            if case .success(let project) = local, let sync {
              let result = sync.fill(project, source: .catalog)
              DispatchQueue.main.sync {
                if let warning = result.warning {
                  self.cloneProgress?.finderWarnings.append(warning)
                }
                self.recordClone(.success(result.row), for: repo)
              }
            } else {
              DispatchQueue.main.sync { self.recordClone(local, for: repo) }
            }
          }, using: run)
      }
      do {
        let result = try await withTaskCancellationHandler {
          try await worker.value
        } onCancel: {
          worker.cancel()
        }
        report.cloned = result.cloned.map(\.slug)
        report.updated = result.updated.map { "\($0.repo.slug) · \($0.local.path)" }
        report.failures = result.failures
        report.unstarted = queue.suffix(result.unstarted).map(\.slug)
        if !result.updated.isEmpty {
          let synced = result.updated.map { $0.local.upstreamKey }
          for key in synced { upstreamFailures.removeValue(forKey: key) }
          do {
            let date = Date()
            try commit { state in
              for key in synced {
                state.fetched[key] = date
                state.upstreamFailures?.removeValue(forKey: key)
              }
            }
          } catch {
            report.issue = "Couldn’t save the last sync time. " + error.localizedDescription
          }
        }
      } catch {
        report.unstarted = queue.map(\.slug)
        report.issue = error.localizedDescription
      }

      checking = nil
      report.failureReasons = cloneProgress?.failures ?? [:]
      report.finderWarnings = cloneProgress?.finderWarnings ?? []
      cloneProgress?.isReconciling = true
      activity = "Refreshing the local inventory…"
      // A failed item may already exist elsewhere in the library. Reconcile the full result once.
      do {
        try await readLibrary(keepingInventory: true)
      } catch {
        let inventoryError = "Couldn’t refresh the local inventory: " + error.localizedDescription
        report.issue = [report.issue, inventoryError].compactMap { $0 }.joined(separator: "\n")
      }
      lastCloneReport = report
      activity = report.summary
    }
  }

  private func recordClone(_ outcome: Result<LocalProject, Error>, for repo: RemoteProject) {
    switch outcome {
    case .success(var row):
      if let identity = row.directoryIdentity, let indexed = gitDirectories[identity] {
        row.path = indexed.path
      }
      if locals.contains(where: { $0.path == row.path }) {
        replace([row])
      } else {
        if let slug = row.githubSlug { localIndex[slug.lowercased()] = row }
        if let identity = row.directoryIdentity { gitDirectories[identity] = row }
        locals.append(row)
      }
      // Several stars may share this destination name, including on case-insensitive volumes.
      indexStarDestinations()
    case .failure(let error):
      cloneProgress?.failures[repo.id] = error.localizedDescription
    }
    cloneProgress?.completed += 1
    cloneProgress?.activeSlug = nil
  }

  func update(_ project: LocalProject) {
    beginUpstreams("Syncing " + project.name) {
      await self.processBatch([project]) { try LocalEngine.update($0) ? .updated : .current }
    }
  }

  private func replace(_ projects: [LocalProject]) {
    let updated = Dictionary(uniqueKeysWithValues: projects.map { ($0.path, $0) })
    setLocals(locals.map { updated[$0.path] ?? $0 })
  }

  func stopChecking() {
    guard let checking else { return }
    cloneProgress?.stopRequested = true
    if upstreamRun?.isRunning == true { upstreamRun?.stopRequested = true }
    checking.cancel()
  }

  func checkUpstreams(_ projects: [LocalProject]) {
    guard !projects.isEmpty else { return }
    beginUpstreams("Checking upstreams") {
      let skipped = projects.filter { !$0.canFetch }.map {
        UpstreamResult($0, .skipped, reason: $0.updateSkipReason ?? "No upstream is configured.")
      }
      await self.processBatch(projects.filter(\.canFetch), skipped: skipped, checkOnly: true) {
        project in
        try LocalEngine.fetch(project)
        return .checked
      }
    }
  }

  func updateEligible(
    _ candidates: [LocalProject],
    using work: @escaping (LocalProject) throws -> Bool = LocalEngine.update
  ) {
    let queue = branchQueue(candidates)
    guard !queue.ready.isEmpty || !queue.skipped.isEmpty else { return }
    beginUpstreams("Updating branches") {
      let skipped = queue.skipped.map { project in
        UpstreamResult(
          project, .skipped,
          reason: self.isLocalOnly(project) ? Self.localOnlyReason : project.updateSkipReason)
      }
      await self.processBatch(queue.ready, skipped: skipped) { project in
        try work(project) ? .updated : .current
      }
    }
  }

  func retryFailedUpdates(
    _ candidates: [LocalProject],
    using work: @escaping (LocalProject) throws -> Bool = LocalEngine.update
  ) {
    let retry = branchQueue(candidates).retry
    guard !retry.isEmpty else { return }
    beginUpstreams("Retrying branches") {
      await self.processBatch(retry) { project in
        try work(project) ? .updated : .current
      }
    }
  }

  private func beginUpstreams(
    _ title: String, preparation: String? = nil, starred: Bool = false,
    work: @escaping () async throws -> Void
  ) {
    guard !busy else { return }
    busy = true
    upstreamRun = UpstreamRun(title: title, preparation: preparation)
    activity = preparation ?? title
    checking = Task {
      do {
        try await work()
        if let run = upstreamRun {
          let counts = Dictionary(grouping: run.results, by: \.status).mapValues(\.count)
          var parts: [String] = []
          if starred {
            let synced = (counts[.updated] ?? 0) + (counts[.current] ?? 0)
            parts.append(
              "Synced \(synced) local starred " + (synced == 1 ? "repository" : "repositories"))
          } else {
            if let n = counts[.updated] { parts.append("\(n) updated") }
            if let n = counts[.current] { parts.append("\(n) up to date") }
            if let n = counts[.checked] { parts.append("\(n) checked") }
          }
          if let n = counts[.skipped] { parts.append("\(n) skipped") }
          if let n = counts[.failed] { parts.append("\(n) failed") }
          if run.finderWarningCount > 0 {
            parts.append(CloneBatchReport.finderWarningCount(run.finderWarningCount))
          }
          if let issue = run.issue { parts.append(issue) }
          if run.stopRequested { parts.append("Stopped") }
          activity = parts.isEmpty ? "Finished" : parts.joined(separator: " · ")
          if run.results.count == 1, let reason = run.results.first?.reason {
            activity += " · " + reason
          }
        }
      } catch is CancellationError {
        activity = "Sync stopped"
      } catch {
        upstreamRun?.issue = error.localizedDescription
        activity = title + " · " + error.localizedDescription
      }
      upstreamRun?.preparation = nil
      upstreamRun?.isRunning = false
      if starred { lastStarSyncSummary = activity }
      checking = nil
      busy = false
    }
  }

  private static let localOnlyReason = "This checkout is set to local only."

  private func processBatch(
    _ candidates: [LocalProject], skipped: [UpstreamResult] = [], checkOnly: Bool = false,
    fromStars: Bool = false,
    operation: @escaping (LocalProject) throws -> UpstreamStatus
  ) async {
    let sync = fillFinderOnSync && !checkOnly ? finderSync : nil
    upstreamRun?.preparation = nil
    let queue = candidates.filter { !isLocalOnly($0) }
    upstreamRun?.total = candidates.count + skipped.count
    upstreamRun?.results =
      skipped
      + candidates.filter(isLocalOnly).map {
        UpstreamResult($0, .skipped, reason: Self.localOnlyReason)
      }
    var fetched: [String: Date] = [:]
    var changedFailures = Set<String>()
    var pending = queue.makeIterator()
    await withTaskGroup(of: (LocalProject, UpstreamResult, LocalProject?).self) { group in
      @MainActor func enqueueNext() {
        guard !Task.isCancelled, let project = pending.next() else { return }
        upstreamRun?.active.append(project)
        group.addTask {
          // Git and Finder calls block their thread. Run them on the blocking queue so four
          // slow fetches cannot occupy Swift's shared pool, which has one thread per core.
          await Blocking.run {
            let status: UpstreamStatus
            var reason: String?
            do {
              status = try operation(project)
            } catch let skip as UpstreamSkipError {
              status = .skipped
              reason = skip.reason
            } catch {
              var failure = error.localizedDescription
              if failure.localizedCaseInsensitiveContains("repository not found") {
                failure =
                  "Check the remote URL and your access. Git could not find the repository.\n"
                  + failure
              }
              return (
                project, UpstreamResult(project, .failed, reason: failure),
                try? LocalEngine.inspect(project)
              )
            }
            do {
              var row = try LocalEngine.inspect(project)
              var result = UpstreamResult(project, status, reason: reason)
              if let sync, row.checkoutKey == project.checkoutKey,
                row.remotesSignature == project.remotesSignature,
                status != .skipped || fromStars
              {
                let filled = sync.fill(row, source: fromStars ? .catalog : .catalogOrGitHub)
                row = filled.row
                result.finderWarning = filled.warning
              }
              return (project, result, row)
            } catch {
              let errorText = "Couldn’t refresh the local status. " + error.localizedDescription
              return (project, UpstreamResult(project, status, reason: reason ?? errorText), nil)
            }
          }
        }
      }
      for _ in 0..<min(4, queue.count) { enqueueNext() }
      for await (attempted, result, row) in group {
        let key = attempted.upstreamKey
        switch result.status {
        case .failed:
          if let reason = result.reason {
            upstreamFailures[key] = UpstreamFailure(
              reason: reason,
              requiresSync: !checkOnly || upstreamFailures[key]?.requiresSync == true)
            changedFailures.insert(key)
          }
        case .checked, .updated, .current:
          for resolved in Set([key, row?.upstreamKey ?? key]) {
            // A successful fetch alone cannot resolve a failed fast-forward.
            if result.status == .checked, upstreamFailures[resolved]?.requiresSync == true,
              row?.issue != nil || row?.upstream == nil || row?.behind != 0
                || row?.missingLocalBranch == true
            {
              continue
            }
            if upstreamFailures.removeValue(forKey: resolved) != nil {
              changedFailures.insert(resolved)
            }
          }
        case .skipped: break
        }
        if let row {
          self.replace([row])
          if result.status == .updated || result.status == .current || result.status == .checked {
            fetched[row.upstreamKey] = Date()
          }
        }
        upstreamRun?.active.removeAll { $0.path == result.path }
        upstreamRun?.results.append(result)
        enqueueNext()
        if let run = upstreamRun {
          activity = "\(run.title) · \(run.completed) of \(run.total)"
        }
      }
    }
    while let project = pending.next() {
      upstreamRun?.results.append(
        UpstreamResult(project, .skipped, reason: "Stopped before this repository started."))
    }
    if !fetched.isEmpty || !changedFailures.isEmpty {
      do {
        try commit { data in
          data.fetched.merge(fetched) { _, new in new }
          if !changedFailures.isEmpty {
            var saved = data.upstreamFailures ?? [:]
            for key in changedFailures { saved[key] = upstreamFailures[key] }
            data.upstreamFailures = saved
          }
        }
      } catch {
        upstreamRun?.issue = "Couldn’t save the upstream status. " + error.localizedDescription
      }
    }
  }

  func applyToFinder(_ project: LocalProject) {
    let values = meta(project)
    perform("Applying metadata to \(project.name)…") {
      do {
        try await Task.detached { try FinderMetadata.apply(values, to: project) }.value
      } catch {
        let failure = error
        if let refreshed = try? await Task.detached(operation: { try LocalEngine.inspect(project) })
          .value
        {
          self.replace([refreshed])
        }
        throw failure
      }
      let refreshed = try await Task.detached { try LocalEngine.inspect(project) }.value
      self.replace([refreshed])
      return "Updated Finder details for \(project.name)"
    }
  }
}
