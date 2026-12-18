import CryptoKit
import Darwin
import Foundation

struct UpstreamSkipError: LocalizedError {
  let reason: String
  var errorDescription: String? { reason }
}

struct LocalProject: Codable, Identifiable, Hashable {
  var id: String { path }
  var path: String
  var name: String
  var collection: String
  var isGit: Bool
  var isArchive: Bool
  var githubSlug: String?
  var branch: String?
  var upstream: String?
  var ahead = 0
  var behind = 0
  var dirty = false
  var issue: String?
  var finderTags: [String] = []
  var finderDescription = ""
  var isLinkedCheckout = false
  var syncRemote: String?
  var syncBranch: String?
  var missingLocalBranch = false
  var directoryIdentity: String?
  var gitMarkerIdentity: String?
  var remotesSignature: Data?
  var updateProtection: String?

  var canFetch: Bool {
    isGit && !isArchive && !isLinkedCheckout && syncRemote != nil
  }
  var updateSkipReason: String? {
    if isArchive { return "Archived checkout." }
    if isLinkedCheckout { return "Linked checkout." }
    if let issue { return issue }
    guard isGit, canFetch, syncBranch != nil, upstream != nil else {
      return "No primary branch or remote is available."
    }
    if ahead > 0 && behind > 0 {
      return "Local and upstream histories have diverged (\(ahead) ahead, \(behind) behind)."
    }
    if ahead > 0 { return "The local branch has \(ahead) unpushed commit(s)." }
    if let updateProtection { return updateProtection }
    if !missingLocalBranch && behind == 0 { return "Already current." }
    return nil
  }
  var canUpdate: Bool { updateSkipReason == nil }
}

enum LocalEngine {
  private static let ignored = Set([
    "node_modules", "vendor", "Pods", "Carthage", "DerivedData",
    "build", "dist", "target", "__pycache__", "venv", "coverage", "bower_components",
  ])
  private static let knownCollections = Set([
    "beamery", "mav9", "personal space", "g-udi", "archives", "archive",
  ])

  private static func git(_ path: String, _ args: [String], timeout: TimeInterval = 30) throws
    -> String
  {
    try Shell.run(
      "git",
      [
        "--no-optional-locks", "-c", "core.fsmonitor=false", "-c",
        "core.hooksPath=/dev/null", "-C", path,
      ] + args, timeout: timeout)
  }

  private static func children(_ url: URL) throws -> [URL] {
    let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey]
    return try FileManager.default.contentsOfDirectory(
      at: url, includingPropertiesForKeys: Array(keys)
    )
    .filter { file in
      let name = file.lastPathComponent
      let stagingPrefix = ".projectshelf-clone-"
      if name == ".git"
        || (name.hasPrefix(stagingPrefix)
          && UUID(uuidString: String(name.dropFirst(stagingPrefix.count))) != nil)
      {
        return false
      }
      let values = try file.resourceValues(forKeys: keys)
      guard values.isDirectory == true, values.isSymbolicLink != true else { return false }
      if name.hasPrefix(".") || ignored.contains(name) || values.isPackage == true {
        return hasGit(file)
      }
      return true
    }
  }

  private static func hasGit(_ url: URL) -> Bool {
    FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path)
  }

  private static func fileIdentity(_ url: URL, requireDirectory: Bool) throws -> String {
    var info = stat()
    guard lstat(url.path, &info) == 0, !requireDirectory || (info.st_mode & S_IFMT) == S_IFDIR
    else {
      throw ShelfError("The project folder is no longer available. Rescan the library.")
    }
    return
      "\(info.st_dev)-\(info.st_ino)-\(info.st_birthtimespec.tv_sec)-\(info.st_birthtimespec.tv_nsec)"
  }

  static func directoryIdentity(at url: URL) throws -> String {
    try fileIdentity(url, requireDirectory: true)
  }

  private static func seed(_ url: URL, collection: String, archive: Bool) -> LocalProject {
    var directory: ObjCBool = false
    let isGit = FileManager.default.fileExists(
      atPath: url.appendingPathComponent(".git").path, isDirectory: &directory)
    var row = LocalProject(
      path: url.path, name: url.lastPathComponent, collection: collection,
      isGit: isGit, isArchive: archive)
    row.directoryIdentity = try? directoryIdentity(at: url)
    let marker = url.appendingPathComponent(".git")
    if isGit { row.gitMarkerIdentity = try? fileIdentity(marker, requireDirectory: false) }
    row.isLinkedCheckout =
      isGit
      && (!directory.boolValue
        || (try? marker.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true)
    return row
  }

  /// The clone engine verified the origin before publishing this checkout to the library.
  static func publishedClone(at url: URL, repo: RemoteProject) -> LocalProject {
    var row = seed(
      url, collection: url.deletingLastPathComponent().lastPathComponent, archive: false)
    do {
      row = try inspect(row)
    } catch {
      row.issue = error.localizedDescription
    }
    if row.isGit && row.githubSlug == nil { row.githubSlug = repo.slug }
    return row
  }

  // A repository is a leaf. Inspect only collection directories, never a project's source tree.
  private static func discover(_ root: URL) throws -> [LocalProject] {
    let root = root.standardizedFileURL.resolvingSymlinksInPath()
    func archive(_ name: String) -> Bool {
      ["beamery", "archive", "archives"].contains(name.lowercased())
    }
    let inArchive = root.pathComponents.contains(where: archive)
    if hasGit(root) {
      return [
        seed(
          root, collection: root.deletingLastPathComponent().lastPathComponent, archive: inArchive)
      ]
    }
    func group(_ url: URL, collection: String, isArchive: Bool, depth: Int) throws -> [LocalProject]
    {
      let row = seed(url, collection: collection, archive: isArchive)
      if row.isGit || depth >= 5 { return [row] }
      let entries: [URL]
      do { entries = try children(url) } catch {
        var unreadable = row
        unreadable.issue = error.localizedDescription
        return [unreadable]
      }
      let isCollection =
        knownCollections.contains(url.lastPathComponent.lowercased())
        || entries.contains(where: hasGit)
        || entries.contains(where: { knownCollections.contains($0.lastPathComponent.lowercased()) })
      guard !entries.isEmpty else { return [row] }
      if !isCollection {
        let markers = [
          ".gitignore", "package.json", "pyproject.toml", "Package.swift", "Cargo.toml", "go.mod",
          "pom.xml",
        ]
        if markers.contains(where: {
          FileManager.default.fileExists(atPath: url.appendingPathComponent($0).path)
        }) {
          return [row]
        }
      }
      let groupName = depth == 0 ? url.lastPathComponent : collection
      let nested = try entries.flatMap {
        try group(
          $0, collection: groupName, isArchive: isArchive || archive($0.lastPathComponent),
          depth: depth + 1)
      }
      return isCollection || nested.contains(where: \.isGit) ? nested : [row]
    }
    return try children(root).flatMap {
      try group(
        $0, collection: root.lastPathComponent,
        isArchive: inArchive || archive($0.lastPathComponent), depth: 0)
    }
  }

  static func scan(root: URL, progress: @escaping (Int) -> Void = { _ in }) throws -> [LocalProject]
  {
    let seeds = try discover(root)
    let queue = OperationQueue()
    queue.maxConcurrentOperationCount = 8
    let accumulator = ScanRows()
    for seed in seeds {
      queue.addOperation {
        var row = seed
        if row.issue == nil {
          do { row = try inspect(seed) } catch { row.issue = error.localizedDescription }
        }
        accumulator.append(row, progress: progress)
      }
    }
    queue.waitUntilAllOperationsAreFinished()
    return accumulator.rows.sorted { left, right in
      let order = left.name.localizedStandardCompare(right.name)
      return order == .orderedSame ? left.path < right.path : order == .orderedAscending
    }
  }

  private final class ScanRows: @unchecked Sendable {
    private let lock = NSLock()
    var rows: [LocalProject] = []
    func append(_ row: LocalProject, progress: (Int) -> Void) {
      lock.lock()
      defer { lock.unlock() }
      rows.append(row)
      progress(rows.count)
    }
  }

  static func localCopies(of slugs: Set<String>, in root: URL) throws -> [String: URL] {
    var wanted = Set(slugs.map { $0.lowercased() })
    var matches: [String: URL] = [:]
    for row in try discover(root) where row.isGit {
      guard let key = try remoteIdentity(row.path).slug?.lowercased(), wanted.contains(key) else {
        continue
      }
      let url = URL(fileURLWithPath: row.path)
      if row.isArchive || row.isLinkedCheckout {
        if matches[key] == nil { matches[key] = url }
      } else {
        matches[key] = url
        wanted.remove(key)
        if wanted.isEmpty { break }
      }
    }
    return matches
  }

  static func localCopy(of slug: String, in root: URL) throws -> URL? {
    try localCopies(of: [slug], in: root)[slug.lowercased()]
  }

  static func githubSlug(from address: String) -> String? {
    let raw = address.trimmingCharacters(in: .whitespacesAndNewlines)
    let path: String
    if let components = URLComponents(string: raw), let host = components.host,
      ["https", "http", "ssh", "git"].contains(components.scheme?.lowercased() ?? ""),
      ["github.com", "www.github.com", "ssh.github.com"].contains(host.lowercased())
    {
      path = components.path
    } else if let colon = raw.firstIndex(of: ":"),
      ["git@github.com", "github.com", "git@ssh.github.com"].contains(raw[..<colon].lowercased())
    {
      path = String(raw[raw.index(after: colon)...])
    } else {
      return nil
    }
    var parts = path.split(separator: "/").map(String.init)
    guard parts.count == 2 else { return nil }
    if parts[1].lowercased().hasSuffix(".git") { parts[1].removeLast(4) }
    let allowed = CharacterSet(
      charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.")
    guard
      parts.allSatisfy({
        !$0.isEmpty && $0 != "." && $0 != ".." && $0.unicodeScalars.allSatisfy(allowed.contains)
      })
    else { return nil }
    return parts.joined(separator: "/")
  }

  // Git resolves includeIf, insteadOf, linked worktree config and nonstandard remote names.
  private static func remoteIdentity(_ path: String) throws -> (
    slug: String?, signature: Data, names: Set<String>
  ) {
    let output = try git(path, ["remote", "-v"])
    let pairs = output.split(separator: "\n").compactMap { line -> (String, String)? in
      guard line.hasSuffix(" (fetch)"), let tab = line.firstIndex(of: "\t") else { return nil }
      return (String(line[..<tab]), String(line[line.index(after: tab)...].dropLast(8)))
    }
    let primary = pairs.first { $0.0 == "origin" } ?? (pairs.count == 1 ? pairs[0] : nil)
    // A changed non-GitHub remote matters too. Keep credentials out of the model.
    let addresses = pairs.map { $0.0 + "\0" + $0.1 }.sorted().joined(separator: "\0")
    var slug = primary.flatMap { githubSlug(from: $0.1) }
    if slug == nil, let (name, _) = primary {
      // A Git insteadOf rule may route a GitHub origin through a local mirror or SSH alias.
      let configured = try git(path, ["config", "--get", "remote." + name + ".url"])
      slug = githubSlug(from: configured)
    }
    return (slug, Data(SHA256.hash(data: Data(addresses.utf8))), Set(pairs.map { $0.0 }))
  }

  private static func finderAttribute(_ path: String, _ key: String) -> Any? {
    let size = getxattr(path, key, nil, 0, 0, XATTR_NOFOLLOW)
    guard size > 0, size < 1_048_576 else { return nil }
    var bytes = Data(count: size)
    let read = bytes.withUnsafeMutableBytes {
      getxattr(path, key, $0.baseAddress, size, 0, XATTR_NOFOLLOW)
    }
    guard read == size else { return nil }
    return try? PropertyListSerialization.propertyList(from: bytes, options: [], format: nil)
  }

  static func inspect(_ project: LocalProject) throws -> LocalProject {
    try inspect(project, reportOperationalErrors: false)
  }

  private static func inspect(_ project: LocalProject, reportOperationalErrors: Bool) throws
    -> LocalProject
  {
    let url = URL(fileURLWithPath: project.path)
    guard url.resolvingSymlinksInPath().standardizedFileURL.path == url.standardizedFileURL.path,
      FileManager.default.fileExists(atPath: url.path)
    else {
      throw UpstreamSkipError(
        reason: "The project moved or now points to another folder. Rescan the library.")
    }
    var row = seed(url, collection: project.collection, archive: project.isArchive)
    let rawTags =
      finderAttribute(row.path, "com.apple.metadata:_kMDItemUserTags") as? [String] ?? []
    row.finderTags = rawTags.map { $0.components(separatedBy: "\n").first ?? $0 }.filter {
      !$0.isEmpty
    }
    row.finderDescription =
      finderAttribute(row.path, "com.apple.metadata:kMDItemFinderComment") as? String ?? ""
    guard row.isGit else { return row }
    do {
      let identity = try remoteIdentity(row.path)
      row.githubSlug = identity.slug
      row.remotesSignature = identity.signature
      guard !row.isArchive else { return row }
      let report = try git(
        row.path,
        [
          "-c", "status.showUntrackedFiles=normal", "status", "--porcelain=v2", "-z",
          "--branch", "--no-ahead-behind", "--untracked-files=normal", "--ignore-submodules=none",
        ])
      for field in report.split(separator: "\0") {
        if field.hasPrefix("# branch.head ") {
          let name = String(field.dropFirst("# branch.head ".count))
          row.branch = name == "(detached)" ? nil : name
        } else if !field.hasPrefix("# ") {
          row.dirty = true
          break
        }
      }
      if !identity.names.isEmpty {
        try inspectPrimary(&row, remotes: identity.names)
      }
    } catch let skip as UpstreamSkipError {
      row.issue = skip.reason
    } catch {
      if reportOperationalErrors { throw error }
      row.issue = error.localizedDescription
    }
    return row
  }

  private static let primaryBranches = ["main", "master"]

  private struct Target {
    let branch: String
    let remote: String
    var source: String { "refs/heads/" + branch }
    var tracking: String { "refs/remotes/" + remote + "/" + branch }
    var remembered: String { "refs/projectshelf/main-first/" + remote }
  }

  private static func inspectPrimary(_ row: inout LocalProject, remotes: Set<String>) throws {
    let format = "%(refname)%00%(symref)%00%(upstream:remotename)%00%(upstream:remoteref)"
    let refs = try git(
      row.path,
      [
        "for-each-ref", "--format=" + format,
        "refs/heads/main", "refs/heads/master", "refs/remotes/*/main", "refs/remotes/*/master",
        "refs/projectshelf/main-first",
      ])
    var cached: [String: String] = [:]
    var configured = Set<String>()
    for line in refs.split(separator: "\n") {
      let fields = line.components(separatedBy: "\0")
      guard fields.count == 4 else {
        throw ShelfError("Git could not read the primary branch references.")
      }
      cached[fields[0]] = fields[1]
      if primaryBranches.contains(where: { fields[0] == "refs/heads/" + $0 }),
        fields[3] == fields[0], remotes.contains(fields[2])
      {
        configured.insert(fields[2])
      }
    }
    let remote: String
    if configured.count == 1, let name = configured.first {
      remote = name
    } else if (configured.isEmpty && remotes.contains("origin")) || configured.contains("origin") {
      remote = "origin"
    } else if remotes.count == 1, let name = remotes.first {
      remote = name
    } else {
      throw UpstreamSkipError(
        reason: "Configure the remote for main or master before syncing this checkout.")
    }
    row.syncRemote = remote
    let choices = primaryBranches.map { Target(branch: $0, remote: remote) }
    let available = choices.filter { cached[$0.tracking] != nil }
    // Record an explicit check separately from Git's remote HEAD. A remote can default to develop
    // and still have a primary suitable for this app. Obsolete cached refs must not win on rescan.
    let remembered = cached["refs/projectshelf/main-first/" + remote]
    guard
      let target = available.first(where: { $0.tracking == remembered })
        ?? available.first
    else {
      throw UpstreamSkipError(
        reason: "Check upstream to discover main or master on " + remote + ".")
    }
    row.syncBranch = target.branch
    row.upstream = remote + "/" + target.branch
    if [target.source, target.tracking].contains(where: { !(cached[$0] ?? "").isEmpty }) {
      throw UpstreamSkipError(
        reason: "The primary branch or its tracking ref points to another ref. Review it in Git.")
    }
    row.missingLocalBranch = cached[target.source] == nil
    if !row.missingLocalBranch {
      let counts = try git(
        row.path,
        ["rev-list", "--left-right", "--count", target.source + "..." + target.tracking, "--"]
      )
      .split(whereSeparator: { $0.isWhitespace }).compactMap { Int($0) }
      guard counts.count == 2 else { throw ShelfError("Git could not compare the primary branch.") }
      row.ahead = counts[0]
      row.behind = counts[1]
    }
    if row.ahead == 0 && (row.behind > 0 || row.missingLocalBranch), !row.isLinkedCheckout {
      row.updateProtection = try protection(for: row, target: target)
    }
  }

  private static func operationInProgress(_ path: String) -> String? {
    let gitDirectory = URL(fileURLWithPath: path).appendingPathComponent(".git")
    let operations = [
      ("MERGE_HEAD", "merge"), ("rebase-merge", "rebase"),
      ("rebase-apply", "rebase or patch application"),
      ("CHERRY_PICK_HEAD", "cherry-pick"), ("REVERT_HEAD", "revert"),
      ("sequencer", "sequenced operation"),
      ("BISECT_START", "bisect"),
    ]
    for (file, operation) in operations
    where FileManager.default.fileExists(atPath: gitDirectory.appendingPathComponent(file).path) {
      return "A Git " + operation + " is in progress."
    }
    return nil
  }

  private static func protection(for row: LocalProject, target: Target) throws -> String? {
    if let pending = operationInProgress(row.path) { return pending }
    let folder = URL(fileURLWithPath: row.path)
    if FileManager.default.fileExists(atPath: folder.appendingPathComponent(".git/worktrees").path)
    {
      let worktrees = try git(row.path, ["worktree", "list", "--porcelain", "-z"])
      for record in worktrees.components(separatedBy: "\0\0") {
        let fields = record.components(separatedBy: "\0")
        if fields.contains("branch " + target.source), let first = fields.first,
          first.hasPrefix("worktree ")
        {
          let other = URL(fileURLWithPath: String(first.dropFirst("worktree ".count)))
          if other.standardizedFileURL.resolvingSymlinksInPath().path
            != folder.standardizedFileURL.resolvingSymlinksInPath().path
          {
            return target.branch + " is checked out in another worktree at " + other.path + "."
          }
        }
      }
    }
    guard row.branch == target.branch else { return nil }
    // Restrict status to paths this fast-forward would touch. This includes ignored files which
    // ordinarily disappear from status, and avoids walking unrelated dependency directories.
    let incoming =
      row.missingLocalBranch
      ? ["ls-tree", "-r", "--name-only", "-z", target.tracking]
      : [
        "diff", "--no-ext-diff", "--no-renames", "--name-only", "-z", target.source,
        target.tracking, "--",
      ]
    let names = try git(row.path, incoming).split(separator: "\0").map(String.init)
    var paths = Set(names)
    var directories = Set<String>()
    for name in names {
      var components = name.split(separator: "/")
      while components.count > 1 {
        components.removeLast()
        let parent = components.joined(separator: "/")
        if !directories.insert(parent).inserted { break }
        // A local file or symlink can occupy the parent of a newly arriving path.
        var info = stat()
        if lstat(folder.appendingPathComponent(parent).path, &info) == 0,
          info.st_mode & S_IFMT != S_IFDIR
        {
          paths.insert(parent)
        }
      }
    }
    let ordered = paths.sorted()
    for start in stride(from: 0, to: ordered.count, by: 96) {
      let chunk = ordered[start..<min(start + 96, ordered.count)]
      if chunk.contains(where: { $0.contains("\u{fffd}") }) {
        return "An incoming path cannot be checked safely with its current filename encoding."
      }
      let changed = try git(
        row.path,
        [
          "--literal-pathspecs", "status", "--porcelain=v1", "-z",
          "--no-renames", "--untracked-files=all", "--ignored=traditional",
          "--ignore-submodules=none", "--",
        ] + chunk)
      if let first = changed.split(separator: "\0").first {
        return "Local changes overlap the incoming path " + String(first.dropFirst(3)) + "."
      }
    }
    return nil
  }

  private static func liveTarget(for row: LocalProject) throws -> Target {
    guard row.canFetch, let remote = row.syncRemote else {
      throw UpstreamSkipError(
        reason: row.issue ?? "This checkout has no available remote for main or master.")
    }
    let response = try git(
      row.path, ["ls-remote", "--heads", "--", remote, "refs/heads/main", "refs/heads/master"],
      timeout: 60)
    let advertised = Set(
      response.split(separator: "\n").compactMap { $0.split(separator: "\t").last.map(String.init) }
    )
    guard let branch = primaryBranches.first(where: { advertised.contains("refs/heads/" + $0) })
    else {
      throw UpstreamSkipError(reason: remote + " has neither main nor master.")
    }
    return Target(branch: branch, remote: remote)
  }

  private static func fetch(_ path: String, target: Target) throws {
    // An explicit refmap prevents configured wildcard fetches from touching unrelated references.
    _ = try git(
      path,
      [
        "fetch", "--no-prune", "--no-tags", "--no-recurse-submodules", "--no-write-fetch-head",
        "--no-auto-maintenance", "--refmap=", "--", target.remote,
        "+" + target.source + ":" + target.tracking,
      ], timeout: 120)
  }

  private static func revalidate(_ selected: LocalProject) throws -> LocalProject {
    guard selected.isGit, !selected.isArchive, !selected.isLinkedCheckout else {
      throw UpstreamSkipError(reason: "This project is read-only.")
    }
    let row = try inspect(selected, reportOperationalErrors: true)
    guard let directory = selected.directoryIdentity, directory == row.directoryIdentity,
      let marker = selected.gitMarkerIdentity, marker == row.gitMarkerIdentity,
      let signature = selected.remotesSignature, signature == row.remotesSignature,
      selected.githubSlug == row.githubSlug
    else {
      throw UpstreamSkipError(
        reason: "This checkout or its remote has changed. Rescan the library before syncing.")
    }
    let top = try git(row.path, ["rev-parse", "--show-toplevel"]).trimmingCharacters(in: .newlines)
    guard try directoryIdentity(at: URL(fileURLWithPath: top)) == directory else {
      throw UpstreamSkipError(
        reason: "Git resolved a different checkout. Rescan the library before syncing.")
    }
    return row
  }

  private static func refresh(_ selected: LocalProject, forUpdate: Bool) throws -> Target {
    let before = try revalidate(selected)
    guard !before.isLinkedCheckout && !before.isArchive else {
      throw UpstreamSkipError(reason: "This project is read-only.")
    }
    let target = try liveTarget(for: before)
    // The remote lookup can take time. Confirm the selected checkout, configured remote and
    // current working tree again before writing a tracking ref.
    let row = try revalidate(before)
    guard row.syncRemote == target.remote, row.branch == before.branch,
      !forUpdate || row.branch == selected.branch
    else {
      throw UpstreamSkipError(
        reason: "The checkout or primary remote changed. Rescan before syncing.")
    }
    if forUpdate, let reason = operationInProgress(row.path) {
      throw UpstreamSkipError(reason: reason)
    }
    for ref in [target.source, target.tracking] {
      if (try? git(row.path, ["symbolic-ref", "--quiet", "--no-recurse", ref])) != nil {
        throw UpstreamSkipError(
          reason: "The primary branch or its tracking ref points to another ref. Review it in Git.")
      }
    }
    try fetch(row.path, target: target)
    let folder = URL(fileURLWithPath: row.path)
    guard try directoryIdentity(at: folder) == row.directoryIdentity,
      try fileIdentity(folder.appendingPathComponent(".git"), requireDirectory: false)
        == row.gitMarkerIdentity
    else {
      throw UpstreamSkipError(reason: "The checkout moved during the fetch. Rescan before syncing.")
    }
    _ = try git(row.path, ["symbolic-ref", target.remembered, target.tracking])
    return target
  }

  static func fetch(_ project: LocalProject) throws {
    _ = try refresh(project, forUpdate: false)
  }

  @discardableResult
  static func update(_ project: LocalProject) throws -> Bool {
    let live = try refresh(project, forUpdate: true)
    let commit = try git(project.path, ["rev-parse", "--verify", live.tracking + "^{commit}"])
      .trimmingCharacters(in: .newlines)
    let row = try revalidate(project)
    guard row.branch == project.branch, row.syncRemote == live.remote, row.syncBranch == live.branch
    else {
      throw UpstreamSkipError(
        reason: "The repository changed during the check. Rescan before updating.")
    }
    if let issue = row.issue { throw ShelfError(issue) }
    if row.ahead > 0 || row.updateProtection != nil, let reason = row.updateSkipReason {
      throw UpstreamSkipError(reason: reason)
    }
    guard row.behind > 0 || row.missingLocalBranch else { return false }
    do {
      if row.branch == live.branch {
        // A branch's configured mergeOptions can turn a fast-forward into a staged squash.
        _ = try git(
          row.path,
          [
            "-c", "branch." + live.branch + ".mergeOptions=", "-c", "submodule.recurse=false",
            "merge", "--ff-only", "--no-autostash", "--no-overwrite-ignore", "--", commit,
          ])
      } else {
        // Git refuses a non-fast-forward and a destination checked out in any linked worktree.
        _ = try git(
          row.path,
          [
            "fetch", "--no-prune", "--no-tags", "--no-recurse-submodules", "--no-write-fetch-head",
            "--no-auto-maintenance", "--refmap=", "--", ".",
            commit + ":refs/heads/" + live.branch,
          ])
      }
    } catch {
      // A checkout or its files can change between the safety check and Git taking its locks.
      // Keep operational errors (including permission, disk and transport failures) distinct.
      if let refreshed = try? inspect(row), let reason = refreshed.updateProtection {
        throw UpstreamSkipError(reason: reason)
      }
      throw error
    }
    let head = try git(row.path, ["rev-parse", "--verify", live.source])
      .trimmingCharacters(in: .newlines)
    guard head == commit else {
      throw ShelfError(
        "Git finished without advancing " + live.branch
          + " to the fetched commit. Rescan the checkout.")
    }
    return true
  }
}
