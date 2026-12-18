import Foundation
import XCTest

@testable import ProjectShelf

final class GitHubTests: XCTestCase {
  private let fs = FileManager.default
  private var root: URL!

  override func setUpWithError() throws {
    root = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fs.createDirectory(at: root, withIntermediateDirectories: false)
    root = root.resolvingSymlinksInPath()
  }

  override func tearDownWithError() throws {
    try fs.removeItem(at: root)
  }

  private func repository(_ slug: String = "someone/Project", source: String = "Starred")
    -> RemoteProject
  {
    RemoteProject(
      slug: slug, description: "", language: nil, topics: [], source: source, excluded: false,
      archived: false)
  }

  private func makeCheckout(_ args: [String]) throws {
    let path = args[3]
    _ = try Shell.run("git", ["init", "-q", path])
    _ = try Shell.run(
      "git", ["-C", path, "remote", "add", "origin", "https://" + args[2] + ".git"])
  }

  func testPaginatedStarredDiscoveryRetainsExcludedAndOwnerIdentity() throws {
    let rows = #"""
      {"full_name":"first/Tool","description":"first\nsecond","language":"Swift","topics":["macos"],"size":3,"archived":false,"fork":true}
      {"full_name":"FIRST/tool","description":null,"language":null,"topics":[],"size":3,"archived":false,"fork":true}
      {"full_name":"other/tool","description":null,"language":null,"topics":[],"size":0,"archived":false,"fork":false}
      {"full_name":"first/retired","description":null,"language":null,"topics":[],"size":2,"archived":true,"fork":false}
      {"full_name":"first/oldBLOG","description":null,"language":null,"topics":[],"size":2,"archived":false,"fork":false}
      """#
    let repos = try GitHub.load("Starred") { executable, args, _ in
      XCTAssertEqual(executable, "gh")
      XCTAssertTrue(args.contains("--paginate"))
      XCTAssertEqual(args.prefix(3), ["api", "--hostname", "github.com"])
      XCTAssertTrue(args.contains("user/starred?sort=created&direction=desc&per_page=100"))
      return rows
    }
    XCTAssertEqual(repos.map(\.id), ["first/tool", "other/tool", "first/retired", "first/oldblog"])
    XCTAssertEqual(repos.map(\.excluded), [false, true, true, true])
    XCTAssertEqual(repos.first?.description, "first\nsecond")
    XCTAssertEqual(repos.first?.topics, ["macos"])
    XCTAssertEqual(repos.first?.language, "Swift")
    XCTAssertEqual(repos[2].archived, true)
  }

  func testOrgAndPersonalRules() throws {
    let row =
      #"{"full_name":"Mav9-Technologies/design-system","description":null,"language":null,"size":2,"archived":true,"fork":true}"#
    let org = try GitHub.load("Mav9") { _, args, _ in
      XCTAssertTrue(args.contains("orgs/Mav9-Technologies/repos?type=all&per_page=100"))
      return row
    }
    XCTAssertEqual(org.first?.excluded, false)
    let personal = try GitHub.load("Personal") { _, args, _ in
      XCTAssertTrue(args.contains("user/repos?affiliation=owner&per_page=100"))
      return row
    }
    XCTAssertEqual(personal.first?.excluded, true)
    XCTAssertThrowsError(try GitHub.load("Gaudi") { _, _, _ in row })
    XCTAssertThrowsError(try GitHub.load("Starred") { _, _, _ in row + "\ninvalid" })
  }

  func testCloneCompletesInCorrectCollectionAndPreservesConcurrentDestination() throws {
    let result = try GitHub.clone(repository("g-udi/cli", source: "Gaudi"), root: root) {
      tool, args, _ in
      XCTAssertEqual(tool, "gh")
      XCTAssertEqual(args.prefix(3), ["repo", "clone", "github.com/g-udi/cli"])
      try makeCheckout(args)
      let checkout = URL(fileURLWithPath: args[3], isDirectory: true)
      try Data("checkout".utf8).write(to: checkout.appendingPathComponent("README"))
      return ""
    }
    XCTAssertEqual(result.path, root.appendingPathComponent("g-udi/cli").path)
    XCTAssertEqual(try String(contentsOf: result.appendingPathComponent("README")), "checkout")
    let destination = root.appendingPathComponent("Project", isDirectory: true)
    let race = try GitHub.cloneStars(
      [repository()], root: root, isStopped: { false }, progress: { _, _, _ in },
      using: { _, args, _ in
        try self.makeCheckout(args)
        try self.fs.createDirectory(at: destination, withIntermediateDirectories: false)
        return ""
      })
    XCTAssertEqual(race.failures.count, 1)
    XCTAssertTrue(race.cloned.isEmpty && race.updated.isEmpty)
    XCTAssertEqual(try fs.contentsOfDirectory(atPath: destination.path), [])
    XCTAssertEqual(try fs.contentsOfDirectory(atPath: root.path).sorted(), ["Project", "g-udi"])
  }

  func testCloneRefusesOccupiedPathsSymlinksAndAlternateLocalIdentity() throws {
    let mustSkip: GitHub.Runner = { _, _, _ in
      XCTFail("An unsafe destination reached the clone command")
      return ""
    }
    let renamed = root.appendingPathComponent("different-name")
    _ = try Shell.run("git", ["init", "-q", renamed.path])
    _ = try Shell.run(
      "git", ["-C", renamed.path, "remote", "add", "origin", "git@github.com:Someone/PROJECT.git"])
    XCTAssertThrowsError(try GitHub.clone(repository(), root: root, using: mustSkip))
    let link = root.appendingPathComponent("Mav9")
    try fs.createSymbolicLink(at: link, withDestinationURL: root)
    XCTAssertThrowsError(
      try GitHub.clone(
        repository("Mav9-Technologies/cli", source: "Mav9"), root: root, using: mustSkip))
    let broken = root.appendingPathComponent("missing-target")
    try fs.createSymbolicLink(
      at: root.appendingPathComponent("collision"), withDestinationURL: broken)
    XCTAssertThrowsError(
      try GitHub.clone(repository("someone/collision"), root: root, using: mustSkip))
    XCTAssertThrowsError(try GitHub.clone(repository("someone/.git"), root: root, using: mustSkip))
    XCTAssertThrowsError(try GitHub.clone(repository("../escape"), root: root, using: mustSkip))
  }

  func testArchiveAndNestedGitFoldersRefuseCloning() throws {
    let mustSkip: GitHub.Runner = { _, _, _ in
      XCTFail("Clone attempted in a protected folder")
      return ""
    }
    let archive = root.appendingPathComponent("Beamery/research")
    try fs.createDirectory(at: archive, withIntermediateDirectories: true)
    XCTAssertThrowsError(try GitHub.clone(repository(), root: archive, using: mustSkip))
    let checkout = root.appendingPathComponent("Mav9")
    _ = try Shell.run("git", ["init", "-q", checkout.path])
    let nested = checkout.appendingPathComponent("sources")
    try fs.createDirectory(at: nested, withIntermediateDirectories: false)
    XCTAssertThrowsError(try GitHub.clone(repository(), root: checkout, using: mustSkip))
    XCTAssertThrowsError(try GitHub.clone(repository(), root: nested, using: mustSkip))
    XCTAssertThrowsError(
      try GitHub.clone(
        repository("Mav9-Technologies/cli", source: "Mav9"), root: root, using: mustSkip))
    XCTAssertEqual(try fs.contentsOfDirectory(atPath: archive.path), [])
    XCTAssertEqual(try fs.contentsOfDirectory(atPath: nested.path), [])
  }

  func testCloneStarsProcessesOnlyEligibleSelectionsAndContinuesPastFailures() throws {
    let nested = root.appendingPathComponent("Mav9/renamed")
    try fs.createDirectory(at: nested, withIntermediateDirectories: true)
    _ = try Shell.run("git", ["init", "-q", nested.path])
    _ = try Shell.run(
      "git", ["-C", nested.path, "remote", "add", "origin", "git@github.com:ORG/already.git"])

    let localMirror = root.appendingPathComponent("unavailable.git")
    _ = try Shell.run(
      "git",
      [
        "-C", nested.path, "config", "url." + localMirror.path + ".insteadOf",
        "git@github.com:ORG/already.git",
      ])
    try fs.createDirectory(
      at: root.appendingPathComponent("occupied"), withIntermediateDirectories: false)
    var excluded = repository("org/skip-me")
    excluded.excluded = true
    let choices = [
      excluded, repository("outside/wrong-source", source: "Personal"), repository("org/first"),
      repository("ORG/FIRST"), repository("org/already"), repository("org/fail"),
      repository("one/same"), repository("two/occupied"), repository("org/last"),
    ]
    var observed: [String] = []
    var finished: [String] = []
    var published: [String] = []
    var failures: [String] = []
    var calls: [String] = []
    let result = try GitHub.cloneStars(
      choices, root: root, isStopped: { false },
      progress: { n, count, repo in
        XCTAssertEqual(n, observed.count + 1)
        XCTAssertEqual(finished, observed)
        XCTAssertEqual(count, 6)
        observed.append(repo.slug)
      },
      finished: { repo, outcome in
        XCTAssertEqual(observed.last, repo.slug)
        finished.append(repo.slug)
        switch outcome {
        case .success(.updated): XCTFail("Unavailable checkout reported an update")
        case .success(.cloned(let url)):
          XCTAssertEqual(url.deletingLastPathComponent().path, self.root.path)
          XCTAssertTrue(self.fs.fileExists(atPath: url.appendingPathComponent(".git").path))
          published.append(repo.slug)
        case .failure(let error):
          failures.append("\(repo.slug) — \(error.localizedDescription)")
        }
      },
      using: { _, args, _ in
        let slug = String(args[2].dropFirst("github.com/".count))
        calls.append(slug)
        if slug == "org/fail" { throw ShelfError("Network unavailable") }
        try self.makeCheckout(args)
        return ""
      })
    XCTAssertEqual(
      observed, ["org/first", "org/already", "org/fail", "one/same", "two/occupied", "org/last"])
    XCTAssertEqual(finished, observed)
    XCTAssertEqual(published, result.cloned.map(\.slug))
    XCTAssertEqual(failures, result.failures)
    XCTAssertEqual(calls, ["org/first", "org/fail", "one/same", "org/last"])
    XCTAssertEqual(result.cloned.map(\.slug), ["org/first", "one/same", "org/last"])
    XCTAssertEqual(result.failures.count, 3)
    XCTAssertTrue(result.failures[0].contains("org/already"))
    XCTAssertTrue(result.failures[1].contains("Network unavailable"))
    XCTAssertTrue(result.failures[2].contains("two/occupied"))
    XCTAssertEqual(result.unstarted, 0)
    XCTAssertEqual(
      Set(try fs.contentsOfDirectory(atPath: root.path)),
      ["Mav9", "occupied", "first", "same", "last"])
  }

  // Use a synthetic GitHub identity routed by Git to a private filesystem fixture.
  private func existingCheckout(at checkout: URL, slug: String, mirror: URL) throws -> String {
    func git(_ cwd: URL, _ args: [String]) throws -> String {
      try Shell.run(
        "git",
        [
          "-C", cwd.path, "-c", "user.name=Shelf Test", "-c", "user.email=test@example.invalid",
          "-c", "commit.gpgsign=false",
        ] + args
      ).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    try fs.createDirectory(at: checkout, withIntermediateDirectories: true)
    _ = try git(root, ["init", "--bare", "-q", "-b", "main", mirror.path])
    _ = try git(checkout, ["init", "-q", "-b", "main"])
    _ = try git(checkout, ["commit", "--allow-empty", "-qm", "initial"])
    let origin = "https://github.com/" + slug + ".git"
    _ = try git(checkout, ["config", "url." + mirror.path + ".insteadOf", origin])
    _ = try git(checkout, ["remote", "add", "origin", origin])
    _ = try git(checkout, ["push", "-qu", "origin", "main"])
    _ = try git(checkout, ["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main"])
    let parent = try git(mirror, ["rev-parse", "main"])
    let tree = try git(mirror, ["rev-parse", "main^{tree}"])
    let newer = try git(mirror, ["commit-tree", tree, "-p", parent, "-m", "new upstream"])
    _ = try git(mirror, ["update-ref", "refs/heads/main", newer, parent])
    return newer
  }

  func testStarSyncUpdatesOccupiedCheckoutAndPrefersActiveExactCopyElsewhere() throws {
    let mirrors = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fs.createDirectory(at: mirrors, withIntermediateDirectories: false)
    defer { try? fs.removeItem(at: mirrors) }
    let destination = root.appendingPathComponent("wanted")
    let newest = try existingCheckout(
      at: destination, slug: "original/wanted", mirror: mirrors.appendingPathComponent("one.git"))
    let duplicateName = root.appendingPathComponent("example")
    _ = try existingCheckout(
      at: duplicateName, slug: "different/example",
      mirror: mirrors.appendingPathComponent("two.git"))
    let renamed = root.appendingPathComponent("Personal Space/renamed")
    let exactHead = try existingCheckout(
      at: renamed, slug: "org/example", mirror: mirrors.appendingPathComponent("three.git"))
    let otherHead = try Shell.run("git", ["-C", duplicateName.path, "rev-parse", "main"])
    let choices = [repository("org/wanted"), repository("org/example")]
    var updating: [String] = []
    var settled: [String] = []
    let result = try GitHub.cloneStars(
      choices, root: root, isStopped: { false }, progress: { _, _, _ in },
      updating: { updating.append($0.slug) },
      finished: { _, outcome in
        switch outcome {
        case .success(.updated(let local)): settled.append(local.path)
        default: XCTFail("Expected to update the existing checkout")
        }
      },
      using: { _, _, _ in
        XCTFail("Existing checkouts must not clone")
        return ""
      })
    XCTAssertEqual(updating, choices.map(\.slug))
    XCTAssertEqual(
      try settled.map { try LocalEngine.directoryIdentity(at: URL(fileURLWithPath: $0)) },
      try [destination, renamed].map { try LocalEngine.directoryIdentity(at: $0) })
    XCTAssertEqual(result.updated.map { $0.repo.slug }, choices.map(\.slug))
    XCTAssertEqual(
      result.updated.compactMap { $0.local.githubSlug }, ["original/wanted", "org/example"])
    XCTAssertTrue(result.cloned.isEmpty)
    XCTAssertTrue(result.failures.isEmpty, result.failures.joined(separator: ", "))
    XCTAssertEqual(
      try Shell.run("git", ["-C", destination.path, "rev-parse", "main"]).trimmingCharacters(
        in: .newlines), newest)
    XCTAssertEqual(
      try Shell.run("git", ["-C", destination.path, "config", "remote.origin.url"])
        .trimmingCharacters(in: .newlines), "https://github.com/original/wanted.git")
    XCTAssertEqual(
      try Shell.run("git", ["-C", renamed.path, "rev-parse", "main"]).trimmingCharacters(
        in: .newlines), exactHead)
    XCTAssertEqual(
      try Shell.run("git", ["-C", duplicateName.path, "rev-parse", "main"]), otherHead)
  }

  func testStarredDestinationPresenceIncludesReadOnlyCatalogEntries() throws {
    var excluded = repository("org/skip")
    excluded.excluded = true
    var archived = repository("org/old")
    archived.archived = true
    let otherSource = repository("org/skip", source: "Personal")
    try fs.createDirectory(
      at: root.appendingPathComponent("skip"), withIntermediateDirectories: false)
    try fs.createSymbolicLink(
      at: root.appendingPathComponent("old"),
      withDestinationURL: root.appendingPathComponent("missing"))
    let occupied = GitHub.occupiedStarDestinations([excluded, archived, otherSource], in: root)
    XCTAssertEqual(Set(occupied.keys), [excluded.id, archived.id])
    let result = try GitHub.cloneStars(
      [excluded, archived], root: root, isStopped: { false },
      progress: { _, _, _ in XCTFail("Ineligible star entered the sync queue") },
      using: { _, _, _ in
        XCTFail("Ineligible star reached clone")
        return ""
      })
    XCTAssertTrue(result.cloned.isEmpty && result.updated.isEmpty)
  }

  func testSyncStarPreservesProtectedDestinationsAndReadOnlyCopies() throws {
    let archive = root.appendingPathComponent("Beamery/archived-copy")
    try fs.createDirectory(at: archive, withIntermediateDirectories: true)
    _ = try Shell.run("git", ["init", "-q", archive.path])
    _ = try Shell.run(
      "git", ["-C", archive.path, "remote", "add", "origin", "https://github.com/org/archived.git"])
    _ = try Shell.run(
      "git",
      [
        "-C", archive.path, "config",
        "url." + root.appendingPathComponent("unavailable.git").path + ".insteadOf",
        "https://github.com/org/archived.git",
      ])
    let link = root.appendingPathComponent("symlink")
    try fs.createSymbolicLink(at: link, withDestinationURL: archive)
    let checkout = root.appendingPathComponent("linked")
    try fs.createDirectory(at: checkout, withIntermediateDirectories: false)
    try ("gitdir: " + archive.appendingPathComponent(".git").path + "\n")
      .write(to: checkout.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
    let runner: GitHub.Runner = { _, _, _ in
      XCTFail("Protected checkout reached clone")
      return ""
    }
    let choices = ["archived", "symlink", "linked"].map { repository("org/" + $0) }
    let result = try GitHub.cloneStars(
      choices, root: root, isStopped: { false }, progress: { _, _, _ in },
      updating: { _ in XCTFail("Protected checkout reached update") }, using: runner)
    XCTAssertEqual(result.failures.count, choices.count)
    XCTAssertTrue(result.cloned.isEmpty && result.updated.isEmpty)
    XCTAssertFalse(fs.fileExists(atPath: root.appendingPathComponent("archived").path))
    XCTAssertEqual(try fs.destinationOfSymbolicLink(atPath: link.path), archive.path)
  }

  func testCloneStarsStopsBetweenTransfersAndSkipsPreflightForEmptySelection() throws {
    var stopped = false
    var progress: [Int] = []
    var finished: [String] = []
    let choices = ["org/first", "org/second", "org/third"].map { repository($0) }
    let result = try GitHub.cloneStars(
      choices, root: root, isStopped: { stopped },
      progress: { index, _, _ in
        progress.append(index)
      },
      finished: { repo, _ in finished.append(repo.slug) },
      using: { _, args, _ in
        stopped = true
        try self.makeCheckout(args)
        return ""
      })
    XCTAssertEqual(progress, [1])
    XCTAssertEqual(finished, ["org/first"])
    XCTAssertEqual(result.cloned.map(\.slug), ["org/first"])
    XCTAssertEqual(result.unstarted, 2)
    XCTAssertTrue(result.failures.isEmpty)

    let unavailable = root.appendingPathComponent("not-a-folder")
    let alreadyStopped = try GitHub.cloneStars(
      choices, root: unavailable, isStopped: { true },
      progress: { _, _, _ in
        XCTFail("Stopped batch began a transfer")
      })
    XCTAssertEqual(alreadyStopped.unstarted, 3)
    let noSelection = try GitHub.cloneStars(
      [], root: unavailable, isStopped: { false },
      progress: { _, _, _ in
        XCTFail("Empty batch began a transfer")
      })
    XCTAssertEqual(noSelection.unstarted, 0)
    XCTAssertTrue(noSelection.failures.isEmpty)
    XCTAssertEqual(try fs.contentsOfDirectory(atPath: root.path), ["first"])
  }

  func testFailedAndConcurrentClonesLeaveDirectoryUsableForRetry() throws {
    let fromStars = repository("g-udi/widget")
    let fromOrg = repository("g-udi/widget", source: "Gaudi")
    XCTAssertThrowsError(
      try GitHub.clone(fromStars, root: root) { _, args, _ in
        try Data("partial".utf8).write(
          to: URL(fileURLWithPath: args[3]).appendingPathComponent("README"))
        XCTAssertThrowsError(
          try GitHub.clone(fromOrg, root: self.root) { _, _, _ in
            XCTFail("A second clone of the same repository started")
            return ""
          })
        throw CocoaError(.fileReadUnknown)
      })
    XCTAssertEqual(try fs.contentsOfDirectory(atPath: root.path), [])
    let result = try GitHub.clone(fromStars, root: root) { _, args, _ in
      try self.makeCheckout(args)
      return ""
    }
    XCTAssertEqual(result.path, root.appendingPathComponent("widget").path)
  }
}
