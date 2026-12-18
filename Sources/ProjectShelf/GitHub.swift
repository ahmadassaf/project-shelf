import Darwin
import Foundation

struct RemoteProject: Codable, Hashable, Identifiable {
  var id: String { slug.lowercased() }
  let slug: String
  let description: String
  let language: String?
  let topics: [String]
  let source: String
  var excluded: Bool
  var archived: Bool
}

enum StarSyncOutcome {
  case cloned(URL)
  case updated(LocalProject)

  var url: URL {
    switch self {
    case .cloned(let url): return url
    case .updated(let local): return URL(fileURLWithPath: local.path)
    }
  }
}

struct CloneBatchResult {
  var cloned: [RemoteProject] = []
  var updated: [(repo: RemoteProject, local: LocalProject)] = []
  var failures: [String] = []
  var unstarted = 0
}

private enum GitHubSource: String {
  case starred = "Starred"
  case personal = "Personal"
  case mav9 = "Mav9"
  case gaudi = "Gaudi"

  init(label: String) throws {
    guard let source = Self(rawValue: label) else {
      throw ShelfError("Unknown GitHub collection: \(label).")
    }
    self = source
  }

  var endpoint: String {
    switch self {
    case .starred: return "user/starred?sort=created&direction=desc&per_page=100"
    case .personal: return "user/repos?affiliation=owner&per_page=100"
    case .mav9: return "orgs/Mav9-Technologies/repos?type=all&per_page=100"
    case .gaudi: return "orgs/g-udi/repos?type=all&per_page=100"
    }
  }

  var directory: String? {
    switch self {
    case .mav9: return "Mav9"
    case .gaudi: return "g-udi"
    default: return nil
    }
  }

  func includesOwner(_ owner: String) -> Bool {
    switch self {
    case .mav9: return owner.lowercased() == "mav9-technologies"
    case .gaudi: return owner.lowercased() == "g-udi"
    default: return true
    }
  }

  func excludes(name: String, archived: Bool, fork: Bool, size: Int) -> Bool {
    if size == 0 || name == "library" { return true }
    switch self {
    case .mav9, .gaudi: return false
    case .personal, .starred:
      let lower = name.lowercased()
      return archived || (self == .personal && fork)
        || ["design-system", "research-library", "books-library"].contains(name)
        || lower.hasPrefix("gaudi") || lower.contains("blog")
    }
  }
}

enum GitHub {
  typealias Runner = (String, [String], TimeInterval) throws -> String

  private struct Repository: Decodable {
    let fullName: String
    let description: String?
    let language: String?
    let topics: [String]?
    let size: Int
    let archived: Bool
    let fork: Bool
  }

  /// Check identities from GitHub and on-disk caches before using them as URL or path components.
  private static func identity(_ slug: String, source: GitHubSource) throws -> (
    owner: String, name: String
  ) {
    let parts = slug.components(separatedBy: "/")
    let allowed = CharacterSet(
      charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
    guard parts.count == 2, source.includesOwner(parts[0]),
      parts.allSatisfy({ part in
        !part.isEmpty && part != "." && part != ".." && part.lowercased() != ".git"
          && part.unicodeScalars.allSatisfy(allowed.contains)
      })
    else {
      throw ShelfError("Invalid GitHub repository identity: \(slug).")
    }
    return (parts[0], parts[1])
  }

  static func load(_ source: String, using run: Runner = Shell.run) throws -> [RemoteProject] {
    let source = try GitHubSource(label: source)
    // gh emits one compact JSON object per repository across all pages. Encoding each object
    // preserves descriptions containing tabs and newlines and avoids retaining unused API fields.
    let rows = try run(
      "gh",
      [
        "api", "--hostname", "github.com", "--paginate", source.endpoint,
        "--jq", ".[] | {full_name,description,language,topics,size,archived,fork} | @json",
      ], 180)
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    var seen = Set<String>()
    return try rows.split(separator: "\n").compactMap { line in
      let repo = try decoder.decode(Repository.self, from: Data(line.utf8))
      let (owner, name) = try identity(repo.fullName, source: source)
      let slug = "\(owner)/\(name)"
      guard seen.insert(slug.lowercased()).inserted else { return nil }
      return RemoteProject(
        slug: slug, description: repo.description ?? "", language: repo.language,
        topics: repo.topics ?? [], source: source.rawValue,
        excluded: source.excludes(
          name: name, archived: repo.archived, fork: repo.fork, size: repo.size),
        archived: repo.archived
      )
    }
  }

  /// A checkout may predate Shelf or belong to a catalog the user has never opened.
  static func details(for slug: String, using run: Runner = Shell.run) throws -> RemoteProject {
    _ = try identity(slug, source: .starred)
    let response = try run(
      "gh",
      [
        "api", "--hostname", "github.com", "repos/" + slug,
        "--jq", "{full_name,description,language,topics,size,archived,fork}",
      ], 30)
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    let repo = try decoder.decode(Repository.self, from: Data(response.utf8))
    guard repo.fullName.lowercased() == slug.lowercased() else {
      throw ShelfError("GitHub redirected this checkout to \(repo.fullName). Check its remote.")
    }
    return RemoteProject(
      slug: repo.fullName, description: repo.description ?? "", language: repo.language,
      topics: repo.topics ?? [], source: "GitHub", excluded: false, archived: repo.archived)
  }

  /// Presence includes excluded stars and dangling symlinks; syncing independently checks eligibility and type.
  static func occupiedStarDestinations(_ stars: [RemoteProject], in root: URL) -> [String: URL] {
    var occupied: [String: URL] = [:]
    for repo in stars where repo.source == "Starred" {
      guard let identity = try? identity(repo.slug, source: .starred) else { continue }
      let url = root.appendingPathComponent(identity.name)
      var info = stat()
      if lstat(url.path, &info) == 0 { occupied[repo.id] = url }
    }
    return occupied
  }

  private static let archiveNames = ["beamery", "archive", "archives"]

  /// The folder picker can select an archive collection, checkout, or one of its subdirectories.
  private static func checkCollection(_ directory: URL) throws {
    let fm = FileManager.default
    var ancestor = directory.standardizedFileURL
    while ancestor.path != "/" {
      if archiveNames.contains(ancestor.lastPathComponent.lowercased()) {
        throw ShelfError(
          "This archive is read-only. Choose the parent Projects folder to clone repositories.")
      }
      let marker = ancestor.appendingPathComponent(".git").path
      var fileInfo = stat()
      let checkout = lstat(marker, &fileInfo) == 0
      let bare = ["HEAD", "objects", "refs"].allSatisfy {
        fm.fileExists(atPath: ancestor.appendingPathComponent($0).path)
      }
      if checkout || bare {
        throw ShelfError(
          "Choose a library folder outside an existing Git repository to clone this project.")
      }
      ancestor.deleteLastPathComponent()
    }
  }

  static func clone(_ repo: RemoteProject, root: URL, using run: Runner = Shell.run) throws -> URL {
    try withLockedLibrary(root) { directory, rootFD in
      try process(
        repo, root: directory, rootFD: rootFD, using: run,
        existingCopy: {
          try LocalEngine.localCopy(of: repo.slug, in: directory)
        }
      ).url
    }
  }

  /// Each one-based progress event is followed by its result before the next item starts.
  static func cloneStars(
    _ repos: [RemoteProject], root: URL, localOnlyCheckouts: Set<String> = [],
    isStopped: () -> Bool,
    progress: (Int, Int, RemoteProject) -> Void,
    updating: (RemoteProject) -> Void = { _ in },
    finished: (RemoteProject, Result<StarSyncOutcome, Error>) -> Void = { _, _ in },
    using run: Runner = Shell.run
  ) throws -> CloneBatchResult {
    var seen = Set<String>()
    let eligible = repos.filter {
      $0.source == GitHubSource.starred.rawValue && !$0.excluded && !$0.archived
        && seen.insert($0.id).inserted
    }
    guard !eligible.isEmpty, !isStopped() else {
      return CloneBatchResult(unstarted: eligible.count)
    }
    return try withLockedLibrary(root) { directory, rootFD in
      let existing = try LocalEngine.localCopies(of: seen, in: directory)
      var result = CloneBatchResult()
      for (offset, repo) in eligible.enumerated() {
        if isStopped() {
          result.unstarted = eligible.count - offset
          break
        }
        progress(offset + 1, eligible.count, repo)
        do {
          let outcome = try process(
            repo, root: directory, rootFD: rootFD, using: run,
            allowUpdate: true, localOnlyCheckouts: localOnlyCheckouts, updating: updating
          ) { existing[repo.id] }
          switch outcome {
          case .cloned: result.cloned.append(repo)
          case .updated(let local): result.updated.append((repo, local))
          }
          finished(repo, .success(outcome))
        } catch {
          result.failures.append("\(repo.slug) — \(error.localizedDescription)")
          finished(repo, .failure(error))
        }
      }
      return result
    }
  }

  /// A whole-library advisory lock also covers overlapping sources whose destination folders differ.
  private static func withLockedLibrary<T>(_ root: URL, perform: (URL, Int32) throws -> T) throws
    -> T
  {
    let root = root.resolvingSymlinksInPath().standardizedFileURL
    try checkCollection(root)
    let rootFD = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard rootFD >= 0 else { throw ShelfError("Cannot open the Projects folder at \(root.path).") }
    defer { close(rootFD) }
    guard flock(rootFD, LOCK_EX | LOCK_NB) == 0 else {
      throw ShelfError("Another clone is using this Projects folder. Try again when it finishes.")
    }
    return try perform(root, rootFD)
  }

  private static func isRegularCheckout(_ checkout: URL) -> Bool {
    let path = checkout.standardizedFileURL
    guard path.path == path.resolvingSymlinksInPath().path,
      !path.pathComponents.contains(where: { archiveNames.contains($0.lowercased()) })
    else { return false }
    var info = stat()
    return lstat(path.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
      && lstat(path.appendingPathComponent(".git").path, &info) == 0
      && (info.st_mode & S_IFMT) == S_IFDIR
  }

  private static func updateExisting(
    _ url: URL, in root: URL, expectedSlug: String?, localOnlyCheckouts: Set<String>,
    willUpdate: () -> Void
  ) throws -> StarSyncOutcome {
    guard isRegularCheckout(url) else {
      throw ShelfError("An existing item at \(url.path) is not an updatable Git checkout.")
    }
    try checkCollection(url.deletingLastPathComponent())
    let relative = url.pathComponents.dropFirst(root.pathComponents.count)
    let collection = relative.dropLast().first ?? root.lastPathComponent
    let selected = try LocalEngine.inspect(
      LocalProject(
        path: url.path, name: url.lastPathComponent, collection: collection, isGit: true,
        isArchive: false))
    guard selected.isGit, !selected.isArchive, !selected.isLinkedCheckout,
      expectedSlug == nil || selected.githubSlug?.lowercased() == expectedSlug
    else {
      throw ShelfError("The checkout at \(url.path) changed. Rescan before syncing.")
    }
    guard !localOnlyCheckouts.contains(selected.checkoutKey) else {
      throw ShelfError("This checkout is set to local only.")
    }
    willUpdate()
    do {
      try LocalEngine.update(selected)
      return .updated(try LocalEngine.inspect(selected))
    } catch {
      throw ShelfError(
        "Couldn’t update \(selected.githubSlug ?? selected.name) at \(url.path). \(error.localizedDescription)"
      )
    }
  }

  private static func process(
    _ repo: RemoteProject, root: URL, rootFD: Int32,
    using run: Runner, allowUpdate: Bool = false, localOnlyCheckouts: Set<String> = [],
    updating: (RemoteProject) -> Void = { _ in },
    existingCopy: () throws -> URL?
  ) throws -> StarSyncOutcome {
    let source = try GitHubSource(label: repo.source)
    let (_, name) = try identity(repo.slug, source: source)
    guard !repo.excluded else {
      throw ShelfError("\(repo.slug) is excluded by this collection’s sync rules.")
    }
    // A long-running batch may outlive a move or replacement of the selected Projects folder.
    var locked = stat()
    var current = stat()
    guard fstat(rootFD, &locked) == 0, lstat(root.path, &current) == 0,
      current.st_ino == locked.st_ino, current.st_dev == locked.st_dev
    else {
      throw ShelfError("The library folder changed. Rescan before cloning more projects.")
    }
    try checkCollection(root)
    let manager = FileManager.default
    var parent = root
    if let directory = source.directory {
      parent = root.appendingPathComponent(directory, isDirectory: true)
      try checkCollection(parent)
      // Open the collection without following a link outside the selected library.
      if mkdirat(rootFD, directory, 0o755) != 0 && errno != EEXIST {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
    }

    let parentFD = openat(
      rootFD, source.directory ?? ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard parentFD >= 0 else {
      throw ShelfError("The collection must be a local folder at \(parent.path).")
    }
    defer { close(parentFD) }
    let destination = parent.appendingPathComponent(name, isDirectory: true)
    var fileInfo = stat()
    let occupied = fstatat(parentFD, name, &fileInfo, AT_SYMLINK_NOFOLLOW) == 0
    guard occupied || errno == ENOENT else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    if occupied && !allowUpdate {
      throw ShelfError("A file or folder already occupies \(destination.path).")
    }
    let existing = try existingCopy()
    if allowUpdate {
      if let existing, isRegularCheckout(existing) {
        return try updateExisting(
          existing, in: root, expectedSlug: repo.id, localOnlyCheckouts: localOnlyCheckouts
        ) { updating(repo) }
      }
      if occupied {
        return try updateExisting(
          destination, in: root, expectedSlug: nil, localOnlyCheckouts: localOnlyCheckouts
        ) { updating(repo) }
      }
    }
    if let existing {
      throw ShelfError("\(repo.slug) already has a local copy at \(existing.path).")
    }

    // Keep partial checkouts out of the library index. An exclusive rename preserves even an
    // empty folder created by another program while the network transfer is running.
    let temporary = parent.appendingPathComponent(
      ".projectshelf-clone-\(UUID().uuidString)", isDirectory: true)
    try manager.createDirectory(at: temporary, withIntermediateDirectories: false)
    defer { try? manager.removeItem(at: temporary) }
    _ = try run(
      "gh", ["repo", "clone", "github.com/\(repo.slug)", temporary.path, "--no-upstream"], 1800)

    let origin = try Shell.run("git", ["-C", temporary.path, "remote", "get-url", "origin"])
    guard LocalEngine.githubSlug(from: origin)?.lowercased() == repo.id else {
      throw ShelfError(
        "The cloned origin differs from \(repo.slug). Refresh this GitHub collection and try again."
      )
    }

    guard
      renameatx_np(parentFD, temporary.lastPathComponent, parentFD, name, UInt32(RENAME_EXCL)) == 0
    else {
      let error = errno
      if error == EEXIST {
        throw ShelfError("A file or folder already occupies \(destination.path).")
      }
      throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)
    }
    return .cloned(destination)
  }
}
