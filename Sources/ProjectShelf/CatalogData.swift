import Darwin
import Foundation

struct ProjectMetadata: Codable, Equatable {
  var tags: [String]
  var description: String

  init(tags: [String], description: String) {
    var seen = Set<String>()
    self.tags = tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    self.description = description.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

struct CatalogData: Codable {
  var metadata: [String: ProjectMetadata] = [:]
  var catalogs: [String: [RemoteProject]] = [:]
  var catalogDates: [String: Date] = [:]
  var fetched: [String: Date] = [:]
  // Optional collections allow libraries saved by earlier releases to load as-is.
  var upstreamFailures: [String: UpstreamFailure]?
  var localOnlyCheckouts: Set<String>?

  static func read(at url: URL) throws -> Self {
    guard FileManager.default.fileExists(atPath: url.path) else { return Self() }
    return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
  }

  static func update(at url: URL, _ edit: (inout Self) -> Void) throws -> Self {
    let directory = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(fd) }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
      throw ShelfError("Another copy of Project Shelf is saving. Try again.")
    }
    var newest = try read(at: url)
    edit(&newest)
    try newest.write(to: url)
    return newest
  }

  func write(to url: URL) throws {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    try JSONEncoder().encode(self).write(to: url, options: .atomic)
  }
}

struct InventorySnapshot: Codable {
  let root: String
  let date: Date
  let projects: [LocalProject]
}

enum StatusKind { case neutral, good, warning, changed }

extension LocalProject {
  // Directory identity keeps annotations attached when a project moves on the same volume.
  var metadataKey: String { directoryIdentity ?? path }
  var checkoutKey: String { metadataKey + "\u{0}" + (gitMarkerIdentity ?? "") }
  var upstreamKey: String {
    [
      metadataKey, gitMarkerIdentity ?? "", remotesSignature?.base64EncodedString() ?? "",
      syncBranch ?? "", upstream ?? "",
    ].joined(separator: "\u{0}")
  }

  var statusLabel: String {
    if isArchive { return "Archive" }
    if !isGit { return "Local folder" }
    if issue != nil { return "Review" }
    if missingLocalBranch { return "Missing branch" }
    if ahead > 0 && behind > 0 { return "Diverged" }
    if dirty { return "Local edits" }
    if behind > 0 { return "Behind \(behind)" }
    if ahead > 0 { return "Ahead \(ahead)" }
    if isLinkedCheckout { return "Worktree" }
    if branch == nil { return "Detached" }
    if upstream == nil { return "Untracked branch" }
    return "In sync"
  }

  var statusKind: StatusKind {
    if isArchive || !isGit { return .neutral }
    if issue != nil || missingLocalBranch || behind > 0 { return .warning }
    if dirty || ahead > 0 { return .changed }
    return upstream == nil || branch == nil || isLinkedCheckout ? .neutral : .good
  }
}

enum FinderMetadata {
  // Colors of the library's sync.sh categories, using Finder's 0–7 label numbers.
  private static let defaultColors = [
    "AI/ML/DS": 4, "Browser Extensions": 5, "Command Line": 6, "DevX": 6,
    "LLM/RAG": 2, "Node.js Modules": 2, "Semantic Web/Knowledge Management": 3,
    "Web Applications": 4,
  ]
  // NSURL asks Finder for its current tag definitions. Resolve them on a temporary folder so
  // the real folder's first write can create its final colored tag without replacing other tags.
  private static let categoryColors: [String: Int] = {
    let fm = FileManager.default
    let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    do {
      try fm.createDirectory(
        at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      defer { try? fm.removeItem(at: scratch) }
      try (scratch as NSURL).setResourceValue(defaultColors.keys.sorted(), forKey: .tagNamesKey)
      let fd = open(scratch.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard fd >= 0 else { return defaultColors }
      defer { close(fd) }
      let tags = try attribute(tagAttribute, on: fd, as: [String].self) ?? []
      var colors = defaultColors
      var hasPalette = false
      for tag in tags {
        let parts = tag.components(separatedBy: "\n")
        if parts.count == 2, defaultColors[parts[0]] != nil, let color = Int(parts[1]),
          (0...7).contains(color)
        {
          colors[parts[0]] = color
          if color > 0 { hasPalette = true }
        }
      }
      // macOS returns all zeroes if Finder preferences are unavailable in this process.
      return hasPalette ? colors : defaultColors
    } catch { return defaultColors }
  }()
  private static let tagAttribute = "com.apple.metadata:_kMDItemUserTags"
  private static let commentAttribute = "com.apple.metadata:kMDItemFinderComment"

  private static func checked(_ project: LocalProject) throws -> LocalProject {
    let current = try LocalEngine.inspect(project)
    guard project.isGit, current.isGit, !current.isArchive, !current.isLinkedCheckout,
      let folder = project.directoryIdentity, current.directoryIdentity == folder,
      let marker = project.gitMarkerIdentity, current.gitMarkerIdentity == marker,
      let signature = project.remotesSignature, current.remotesSignature == signature,
      let expected = project.githubSlug, !expected.isEmpty,
      current.githubSlug?.caseInsensitiveCompare(expected) == .orderedSame
    else {
      throw ShelfError(
        "Finder details require the same local checkout and GitHub repository. Rescan the library.")
    }
    return current
  }

  private static func posixError() -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
  }

  // Treat unreadable or malformed metadata as an error, never as a missing field.
  private static func attribute<T>(_ key: String, on fd: Int32, as type: T.Type) throws -> T? {
    let size = fgetxattr(fd, key, nil, 0, 0, 0)
    if size < 0 {
      if errno == ENOATTR { return nil }
      throw posixError()
    }
    guard size > 0, size <= 1_048_576 else {
      throw ShelfError("The existing Finder attribute cannot be read safely.")
    }
    var data = Data(count: size)
    let count = data.withUnsafeMutableBytes { fgetxattr(fd, key, $0.baseAddress, size, 0, 0) }
    guard count >= 0 else { throw posixError() }
    guard count == size,
      let value = try PropertyListSerialization.propertyList(from: data, format: nil) as? T
    else { throw ShelfError("The existing Finder attribute has an unexpected format.") }
    return value
  }

  private static func fillTag(_ category: String, at folder: URL, fd: Int32) throws {
    let current = try attribute(tagAttribute, on: fd, as: [String].self)
    guard current?.isEmpty != false else { return }
    let oldLabel = try folder.resourceValues(forKeys: [.labelNumberKey]).labelNumber ?? 0
    guard oldLabel == 0 else { return }
    guard let color = categoryColors[category] else {
      throw ShelfError("The suggested Finder category is unknown.")
    }
    let tags = [category + "\n" + String(color)]
    let value = try PropertyListSerialization.data(
      fromPropertyList: tags, format: .binary, options: 0)
    let result = value.withUnsafeBytes {
      fsetxattr(
        fd, tagAttribute, $0.baseAddress, value.count, 0,
        current == nil ? XATTR_CREATE : XATTR_REPLACE)
    }
    if result < 0 {
      // Finder or another process may have added a tag after the initial lookup.
      if errno == EEXIST, let live = try attribute(tagAttribute, on: fd, as: [String].self),
        !live.isEmpty
      {
        return
      }
      throw posixError()
    }
    guard try attribute(tagAttribute, on: fd, as: [String].self) == tags else {
      throw ShelfError("Finder's tags changed before the category could be verified.")
    }
    try (folder as NSURL).setResourceValue(NSNumber(value: color), forKey: .labelNumberKey)
    let label =
      try (folder as NSURL).resourceValues(forKeys: [.labelNumberKey])[.labelNumberKey] as? NSNumber
    guard label?.intValue == color, try attribute(tagAttribute, on: fd, as: [String].self) == tags
    else {
      throw ShelfError("Finder could not verify the category color.")
    }
  }

  private static func fillComment(at folder: URL, with description: String) throws -> String {
    let script = """
      on run argv
          set targetFolder to POSIX file (item 1 of argv) as alias
          set proposed to item 2 of argv
          tell application "Finder"
              set existing to comment of targetFolder
              if existing is missing value or existing is "" then
                  set comment of targetFolder to proposed
                  set existing to comment of targetFolder
                  considering case
                      if existing is not proposed then error "Finder could not verify the folder comment."
                  end considering
              end if
              return existing
          end tell
      end run
      """
    let reply = try Shell.run("/usr/bin/osascript", ["-e", script, "--", folder.path, description])
    return reply.hasSuffix("\n") ? String(reply.dropLast()) : reply
  }

  static func fillMissing(_ metadata: ProjectMetadata, for project: LocalProject) throws
    -> LocalProject
  {
    try fillMissing(metadata, for: project, comment: fillComment)
  }

  static func fillMissing(
    _ metadata: ProjectMetadata, for project: LocalProject, comment: (URL, String) throws -> String
  ) throws -> LocalProject {
    let fd = open(project.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw posixError() }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0 else { throw posixError() }
    // A volume-relative object ID follows the original directory even if the path is replaced
    // while Finder is answering an Apple event. The open descriptor prevents inode reuse.
    let stable = URL(fileURLWithPath: "/.vol/\(info.st_dev)/\(info.st_ino)", isDirectory: true)
    let current = try checked(project)
    guard try LocalEngine.directoryIdentity(at: stable) == current.directoryIdentity else {
      throw ShelfError("Finder could not resolve the original folder on this volume.")
    }

    var errors: [String] = []
    if let category = metadata.tags.first {
      do { try fillTag(category, at: stable, fd: fd) } catch {
        errors.append("Finder tag: " + error.localizedDescription)
      }
    }
    var liveComment: String?
    if !metadata.description.isEmpty {
      do {
        if try (attribute(commentAttribute, on: fd, as: String.self) ?? "").isEmpty {
          _ = try checked(project)
          liveComment = try comment(stable, metadata.description)
        }
      } catch { errors.append("Finder comment: " + error.localizedDescription) }
    }
    if !errors.isEmpty { throw ShelfError(errors.joined(separator: "\n")) }
    var result = try checked(project)
    if let liveComment { result.finderDescription = liveComment }
    return result
  }

  static func apply(_ metadata: ProjectMetadata, to project: LocalProject) throws {
    let folder = URL(fileURLWithPath: project.path)
    let current = try LocalEngine.inspect(project)
    guard let expected = project.directoryIdentity, current.directoryIdentity == expected else {
      throw ShelfError(
        "This folder has moved. Rescan your library before applying Finder metadata.")
    }
    // Finder maintains its own comment cache. Pass data as argv so it is never interpreted as script.
    let script = """
      on run argv
          set targetFolder to POSIX file (item 1 of argv) as alias
          tell application "Finder" to set comment of targetFolder to (item 2 of argv)
      end run
      """
    let commentChanged = current.finderDescription != metadata.description
    if commentChanged {
      _ = try Shell.run(
        "/usr/bin/osascript", ["-e", script, "--", folder.path, metadata.description])
    }
    guard Set(current.finderTags) != Set(metadata.tags) else { return }
    do {
      guard try LocalEngine.directoryIdentity(at: folder) == expected else {
        throw ShelfError("The folder changed during this operation. Rescan your library.")
      }
      try (folder as NSURL).setResourceValue(metadata.tags, forKey: .tagNamesKey)
    } catch {
      let prefix =
        commentChanged
        ? "Finder saved the comment, but could not apply the tags. "
        : "Finder could not apply the tags. "
      throw ShelfError(prefix + error.localizedDescription)
    }
  }
}
