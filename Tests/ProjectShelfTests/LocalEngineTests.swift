import Darwin
import Foundation
import XCTest

@testable import ProjectShelf

final class LocalEngineTests: XCTestCase {
  private var sandbox: URL!
  private var projects: URL!
  private var remote: URL!
  private var local: URL!

  override func setUpWithError() throws {
    sandbox = FileManager.default.temporaryDirectory.appendingPathComponent(
      "ShelfGit-" + UUID().uuidString
    ).resolvingSymlinksInPath()
    projects = sandbox.appendingPathComponent("Projects")
    remote = sandbox.appendingPathComponent("source.git")
    try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    if let sandbox { try FileManager.default.removeItem(at: sandbox) }
  }

  @discardableResult
  private func git(_ directory: URL, _ args: String...) throws -> String {
    try Shell.run(
      "git",
      [
        "-c", "user.name=Shelf Test", "-c", "user.email=shelf@example.invalid", "-c",
        "commit.gpgsign=false",
        "-C", directory.path,
      ] + args
    ).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private func makeRepository(_ name: String, owner: String = "Mav9-Technologies") throws {
    local = projects.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
    try git(sandbox, "init", "--bare", "-b", "main", remote.path)
    try git(local, "init", "-b", "main")
    try git(local, "commit", "--allow-empty", "-m", "Initial")
    let origin =
      name.hasPrefix("Mav9/") ? "https://github.com/" + owner + "/fixture.git" : remote.path
    if origin != remote.path {
      try git(local, "config", "url." + remote.path + ".insteadOf", origin)
    }
    try git(local, "remote", "add", "origin", origin)
    try git(local, "push", "-u", "origin", "main")
    try git(local, "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main")
  }

  // Generate a new commit in the bare remote without creating a duplicate checkout.
  private func advanceRemote(_ branch: String = "main", files: [String: String] = [:]) throws
    -> String
  {
    let ref = "refs/heads/" + branch
    let head = try git(remote, "rev-parse", ref)
    try git(remote, "read-tree", head)
    for (path, content) in files.sorted(by: { $0.key < $1.key }) {
      let data = sandbox.appendingPathComponent("fixture-blob")
      try content.write(to: data, atomically: true, encoding: .utf8)
      let blob = try git(remote, "hash-object", "-w", data.path)
      try git(remote, "update-index", "--add", "--cacheinfo", "100644", blob, path)
    }
    let tree = try git(remote, "write-tree")
    let new = try git(remote, "commit-tree", tree, "-p", head, "-m", "Upstream change")
    try git(remote, "update-ref", ref, new, head)
    return new
  }

  private func current() throws -> LocalProject {
    let rows = try LocalEngine.scan(root: projects)
    XCTAssertEqual(rows.count, 1)
    return try XCTUnwrap(rows.first { $0.name == local.lastPathComponent })
  }

  func testMixedArchiveNestedCollectionsAndGitIdentities() throws {
    let archive = projects.appendingPathComponent("Beamery/Snapshot")
    let named = projects.appendingPathComponent("Personal Space/.github")
    let vendor = projects.appendingPathComponent("node_modules/ignore")
    let symlink = projects.appendingPathComponent("also-snapshot")
    for url in [archive, named, vendor] {
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    try git(named, "init", "-b", "main")
    try git(named, "remote", "add", "origin", "git@github.com:example/renamed.git")
    try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: archive)
    let linked = projects.appendingPathComponent("Mav9-work")
    try FileManager.default.createDirectory(at: linked, withIntermediateDirectories: true)
    try ("gitdir: " + named.appendingPathComponent(".git").path + "\n").write(
      to: linked.appendingPathComponent(".git"), atomically: false, encoding: .utf8)
    func attribute(_ key: String, _ value: Any) throws {
      let data = try PropertyListSerialization.data(
        fromPropertyList: value, format: .binary, options: 0)
      XCTAssertEqual(
        data.withUnsafeBytes { setxattr(archive.path, key, $0.baseAddress, data.count, 0, 0) }, 0)
    }
    try attribute("com.apple.metadata:_kMDItemUserTags", ["Archive\n2"])
    try attribute("com.apple.metadata:kMDItemFinderComment", "Design snapshots")

    let rows = try LocalEngine.scan(root: projects)
    XCTAssertEqual(Set(rows.map(\.name)), ["Snapshot", ".github", "Mav9-work"])
    let snapshot = try XCTUnwrap(rows.first { $0.name == "Snapshot" })
    XCTAssertTrue(snapshot.isArchive)
    XCTAssertFalse(snapshot.isGit)
    XCTAssertEqual(snapshot.finderTags, ["Archive"])
    XCTAssertEqual(snapshot.finderDescription, "Design snapshots")
    let project = try XCTUnwrap(rows.first { $0.name == ".github" })
    XCTAssertEqual(project.collection, "Personal Space")
    XCTAssertEqual(project.githubSlug, "example/renamed")
    XCTAssertEqual(project.branch, "main")
    XCTAssertTrue(project.canFetch)
    let link = try XCTUnwrap(rows.first { $0.name == "Mav9-work" })
    XCTAssertTrue(link.isLinkedCheckout)
    XCTAssertFalse(link.canFetch)
    XCTAssertThrowsError(try LocalEngine.update(link))
    let archiveRepo = archive.appendingPathComponent("older")
    try git(archive, "init", "-b", "main", archiveRepo.path)
    try git(archiveRepo, "remote", "add", "origin", "git@github.com:example/renamed.git")
    let duplicateMatch = try XCTUnwrap(LocalEngine.localCopy(of: "EXAMPLE/Renamed", in: projects))
    XCTAssertEqual(
      try LocalEngine.directoryIdentity(at: duplicateMatch),
      try LocalEngine.directoryIdentity(at: named))
    XCTAssertEqual(LocalEngine.githubSlug(from: "https://github.com/A/B.git/"), "A/B")
    XCTAssertEqual(LocalEngine.githubSlug(from: "ssh://git@github.com:22/A/B.git"), "A/B")
    XCTAssertNil(LocalEngine.githubSlug(from: "https://not-github.com/A/B"))
    XCTAssertNil(LocalEngine.githubSlug(from: "https://github.com/A/B/extra"))
  }

  func testUnnamedNestedCollectionsAndLooseProjects() throws {
    let nested = projects.appendingPathComponent("Workspace/Research/Parsers/yaml")
    let loose = projects.appendingPathComponent("Notebook")
    for url in [nested, loose.appendingPathComponent("assets/photos")] {
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    try git(nested, "init", "-b", "main")
    let rows = try LocalEngine.scan(root: projects)
    XCTAssertEqual(Set(rows.map(\.name)), ["yaml", "Notebook"])
    XCTAssertEqual(rows.first { $0.isGit }?.collection, "Workspace")
  }

  func testHiddenCheckoutsRemainDiscoverableAfterPublication() throws {
    let published = projects.appendingPathComponent(".dotfiles")
    let staging = projects.appendingPathComponent(".projectshelf-clone-" + UUID().uuidString)
    let hiddenChild = projects.appendingPathComponent(".cache/embedded")
    for directory in [published, staging, hiddenChild] {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try git(directory, "init", "-b", "main")
    }
    try git(published, "remote", "add", "origin", "https://github.com/example/.dotfiles.git")
    let rows = try LocalEngine.scan(root: projects)
    XCTAssertEqual(rows.map(\.name), [".dotfiles"])
    XCTAssertEqual(rows.first?.githubSlug, "example/.dotfiles")
    let found = try XCTUnwrap(LocalEngine.localCopy(of: "example/.dotfiles", in: projects))
    XCTAssertEqual(
      try LocalEngine.directoryIdentity(at: found), try LocalEngine.directoryIdentity(at: published)
    )
  }

  func testCheckAndFastForwardUsingTheConfiguredRemoteAndBranch() throws {
    try makeRepository("tools")
    try git(local, "remote", "rename", "origin", "source")
    let initial = try current()
    XCTAssertEqual(initial.upstream, "source/main")
    XCTAssertFalse(initial.canUpdate)
    let new = try advanceRemote()
    try LocalEngine.fetch(initial)
    let pending = try current()
    XCTAssertEqual(pending.behind, 1)
    XCTAssertTrue(pending.canUpdate)
    XCTAssertTrue(try LocalEngine.update(pending))
    XCTAssertFalse(try LocalEngine.update(pending))
    XCTAssertEqual(try git(local, "rev-parse", "HEAD"), new)
    XCTAssertFalse(try current().canUpdate)
  }

  func testStaleSelectionRefusesChangedDirectoryAndRemote() throws {
    try makeRepository("work")
    let selected = try current()
    let original = try git(local, "rev-parse", "origin/main")
    _ = try advanceRemote()
    let otherURL = "file://" + remote.path
    try git(local, "remote", "set-url", "origin", otherURL)
    XCTAssertThrowsError(try LocalEngine.fetch(selected))
    XCTAssertThrowsError(try LocalEngine.update(selected))
    XCTAssertEqual(try git(local, "rev-parse", "origin/main"), original)
    try git(local, "remote", "set-url", "origin", remote.path)
    let moved = sandbox.appendingPathComponent("previous")
    try FileManager.default.moveItem(at: local, to: moved)
    try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
    // Keep all Git metadata, branch names and remote URLs identical in the replacement directory.
    try FileManager.default.moveItem(
      at: moved.appendingPathComponent(".git"), to: local.appendingPathComponent(".git"))
    XCTAssertThrowsError(try LocalEngine.fetch(selected))
    XCTAssertThrowsError(try LocalEngine.update(selected))
    XCTAssertEqual(try git(local, "rev-parse", "origin/main"), original)
    XCTAssertNotEqual(try current().directoryIdentity, selected.directoryIdentity)
  }

  func testUnrelatedIndexAndWorktreeChangesSurviveAndDivergenceIsSkipped() throws {
    try makeRepository("work")
    let notes = local.appendingPathComponent("my notes")
    let staged = local.appendingPathComponent("staged")
    try "original".write(to: notes, atomically: true, encoding: .utf8)
    try git(local, "add", "my notes")
    try git(local, "commit", "-m", "Add notes")
    try git(local, "push", "origin", "main")
    let remoteHead = try advanceRemote(files: ["incoming": "new content"])
    try LocalEngine.fetch(current())
    let pending = try current()
    try "unfinished".write(to: notes, atomically: true, encoding: .utf8)
    try "staged draft".write(to: staged, atomically: true, encoding: .utf8)
    try git(local, "add", "staged")
    try git(local, "config", "branch.main.mergeOptions", "--squash")
    try git(local, "config", "merge.autostash", "true")
    let stagedDiff = try git(local, "diff", "--cached")
    let before = try current()
    XCTAssertTrue(before.dirty)
    XCTAssertTrue(before.canUpdate)
    XCTAssertNil(before.updateSkipReason)
    XCTAssertTrue(try LocalEngine.update(pending))
    XCTAssertEqual(try git(local, "rev-parse", "HEAD"), remoteHead)
    XCTAssertEqual(try String(contentsOf: notes, encoding: .utf8), "unfinished")
    XCTAssertEqual(try git(local, "diff", "--cached"), stagedDiff)
    XCTAssertFalse(try LocalEngine.update(pending))
    _ = try advanceRemote(files: ["more upstream": "change"])
    try git(local, "commit", "-m", "My local commit")
    let divergentHead = try git(local, "rev-parse", "HEAD")
    XCTAssertThrowsError(try LocalEngine.update(pending)) { error in
      XCTAssertTrue((error as? UpstreamSkipError)?.reason.contains("diverged") == true)
    }
    let divergence = try current()
    XCTAssertEqual(divergence.ahead, 1)
    XCTAssertEqual(divergence.behind, 1)
    XCTAssertFalse(divergence.canUpdate)
    XCTAssertTrue(divergence.updateSkipReason?.contains("diverged") == true)
    XCTAssertEqual(try git(local, "rev-parse", "HEAD"), divergentHead)
  }

  func testOverlappingStagedUnstagedUntrackedAndIgnoredPathsAreSkipped() throws {
    try makeRepository("work")
    func write(_ path: String, _ content: String) throws {
      try content.write(to: local.appendingPathComponent(path), atomically: false, encoding: .utf8)
    }
    try write("tracked", "base")
    try write(".gitignore", "ignored\n")
    try git(local, "add", "tracked", ".gitignore")
    try git(local, "commit", "-m", "Track baseline")
    try git(local, "push", "origin", "main")
    let original = try git(local, "rev-parse", "HEAD")
    let latest = try advanceRemote(files: [
      "tracked": "upstream", "new": "upstream", "ignored": "upstream", "nested/entry": "upstream",
    ])
    let selected = try current()
    try LocalEngine.fetch(selected)
    func assertSkipped(_ path: String, content: String, staged: Bool = false) throws {
      try write(path, content)
      if staged { try git(local, "add", "--", path) }
      let index = try git(local, "diff", "--cached")
      let pending = try current()
      XCTAssertFalse(pending.canUpdate, path)
      XCTAssertTrue(pending.updateSkipReason?.contains(path) == true, path)
      XCTAssertThrowsError(try LocalEngine.update(selected)) { error in
        XCTAssertTrue(
          (error as? UpstreamSkipError)?.reason.contains(path) == true, String(describing: error))
      }
      XCTAssertEqual(try git(local, "rev-parse", "HEAD"), original, path)
      XCTAssertEqual(try git(local, "diff", "--cached"), index, path)
      XCTAssertEqual(
        try String(contentsOf: local.appendingPathComponent(path), encoding: .utf8), content)
      if path == "tracked" {
        try git(local, "restore", "--staged", "--worktree", "--", path)
      } else {
        try FileManager.default.removeItem(at: local.appendingPathComponent(path))
      }
    }
    try assertSkipped("tracked", content: "unstaged draft")
    try assertSkipped("tracked", content: "staged draft", staged: true)
    try assertSkipped("tracked", content: "upstream", staged: true)
    try assertSkipped("new", content: "untracked draft")
    try assertSkipped("ignored", content: "ignored work")
    try assertSkipped("nested", content: "file blocking incoming directory")
    XCTAssertTrue(try LocalEngine.update(selected))
    XCTAssertEqual(try git(local, "rev-parse", "HEAD"), latest)
  }

  func testInProgressGitOperationIsSkippedAndTransferErrorsRemainFailures() throws {
    try makeRepository("work")
    let selected = try current()
    _ = try advanceRemote(files: ["upstream": "change"])
    try LocalEngine.fetch(selected)
    let original = try git(local, "rev-parse", "HEAD")
    let merge = local.appendingPathComponent(".git/MERGE_HEAD")
    try (original + "\n").write(to: merge, atomically: false, encoding: .utf8)
    XCTAssertTrue(try current().updateSkipReason?.contains("merge is in progress") == true)
    XCTAssertThrowsError(try LocalEngine.update(selected)) { error in
      XCTAssertTrue((error as? UpstreamSkipError)?.reason.contains("merge is in progress") == true)
    }
    XCTAssertEqual(try git(local, "rev-parse", "HEAD"), original)
    try FileManager.default.removeItem(at: merge)
    try git(local, "remote", "set-url", "origin", sandbox.appendingPathComponent("absent.git").path)
    let unavailable = try current()
    XCTAssertThrowsError(try LocalEngine.update(unavailable)) { error in
      XCTAssertFalse(error is UpstreamSkipError)
    }
  }

  func testBranchOwnedByAnotherCheckoutIsSkipped() throws {
    try makeRepository("work")
    try git(local, "switch", "-c", "feature/notes")
    let original = try git(local, "rev-parse", "main")
    _ = try advanceRemote()
    try LocalEngine.fetch(current())
    // Model Git's registry for an existing locked checkout on an unavailable drive.
    let claim = local.appendingPathComponent(".git/worktrees/offline")
    try FileManager.default.createDirectory(at: claim, withIntermediateDirectories: true)
    for (file, value) in [
      "gitdir": sandbox.appendingPathComponent("offline/.git").path, "HEAD": "ref: refs/heads/main",
      "commondir": "../..", "locked": "external drive",
    ] {
      try (value + "\n").write(
        to: claim.appendingPathComponent(file), atomically: false, encoding: .utf8)
    }
    let row = try current()
    XCTAssertFalse(row.canUpdate)
    XCTAssertTrue(row.updateSkipReason?.contains("another worktree") == true)
    XCTAssertThrowsError(try LocalEngine.update(row)) { error in
      XCTAssertTrue((error as? UpstreamSkipError)?.reason.contains("another worktree") == true)
    }
    XCTAssertEqual(try git(local, "rev-parse", "main"), original)
  }

  func testMav9DefaultCanAdvanceWhileFeatureBranchStaysDirty() throws {
    try makeRepository("Mav9/tool")
    try git(local, "switch", "-c", "feature/fixture")
    let featureHead = try git(local, "rev-parse", "HEAD")
    let notes = local.appendingPathComponent("work")
    try "private".write(to: notes, atomically: true, encoding: .utf8)
    let new = try advanceRemote()
    try LocalEngine.fetch(current())
    let pending = try current()
    XCTAssertEqual(pending.branch, "feature/fixture")
    XCTAssertEqual(pending.syncBranch, "main")
    XCTAssertTrue(pending.dirty)
    XCTAssertTrue(pending.canUpdate)
    try LocalEngine.update(pending)
    XCTAssertEqual(try git(local, "rev-parse", "main"), new)
    XCTAssertEqual(try git(local, "rev-parse", "HEAD"), featureHead)
    XCTAssertEqual(try git(local, "branch", "--show-current"), "feature/fixture")
    XCTAssertEqual(try String(contentsOf: notes, encoding: .utf8), "private")
  }

  func testForeignOriginInMav9UpdatesPrimaryFromFeatureBranch() throws {
    try makeRepository("Mav9/rdf-tests", owner: "w3c")
    try git(local, "switch", "-c", "feature/suite")
    try git(local, "branch", "--set-upstream-to=origin/main")
    _ = try advanceRemote()
    let start = try current()
    XCTAssertEqual(start.githubSlug, "w3c/fixture")
    XCTAssertEqual(start.syncBranch, "main")
    try LocalEngine.fetch(start)
    try LocalEngine.update(current())
    XCTAssertNotEqual(
      try git(local, "rev-parse", "feature/suite"), try git(remote, "rev-parse", "main"))
    XCTAssertEqual(try git(local, "rev-parse", "main"), try git(remote, "rev-parse", "main"))
  }

  func testMav9MissingAndStaleDefaultReferences() throws {
    try makeRepository("Mav9/tool")
    try git(local, "switch", "-c", "feature/test")
    let stored = try git(local, "rev-parse", "HEAD")
    try git(local, "branch", "-d", "main")
    try git(local, "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/old")
    try git(local, "update-ref", "-d", "refs/remotes/origin/main")
    let stale = try current()
    XCTAssertNotNil(stale.issue)
    XCTAssertTrue(stale.canFetch)
    try LocalEngine.fetch(stale)
    let missing = try current()
    XCTAssertTrue(missing.missingLocalBranch)
    XCTAssertTrue(missing.canUpdate)
    try LocalEngine.update(missing)
    XCTAssertEqual(try git(local, "rev-parse", "refs/heads/main"), stored)
    XCTAssertEqual(try git(local, "branch", "--show-current"), "feature/test")
    XCTAssertFalse(try current().missingLocalBranch)
  }

  func testDirectSyncFromDetachedHeadDiscoversMasterWithoutCachedRefs() throws {
    try makeRepository("personal")
    let original = try git(local, "rev-parse", "HEAD")
    try git(remote, "branch", "-m", "main", "master")
    try git(local, "branch", "-m", "main", "master")
    try git(local, "switch", "--detach", "HEAD")
    try git(local, "update-ref", "-d", "refs/remotes/origin/main")
    let notes = local.appendingPathComponent("my draft")
    try "keep this".write(to: notes, atomically: true, encoding: .utf8)
    let before = try current()
    XCTAssertNil(before.branch)
    XCTAssertNil(before.syncBranch)
    XCTAssertTrue(before.canFetch)
    XCTAssertTrue(before.dirty)
    let new = try advanceRemote("master")
    try LocalEngine.update(before)
    XCTAssertEqual(try git(local, "rev-parse", "master"), new)
    XCTAssertEqual(try git(local, "rev-parse", "HEAD"), original)
    XCTAssertEqual(try git(local, "branch", "--show-current"), "")
    XCTAssertEqual(try String(contentsOf: notes, encoding: .utf8), "keep this")
    XCTAssertEqual(try current().syncBranch, "master")
  }

  func testMainWinsOverRemoteDefaultAndDeletedMainFallsBackToLiveMaster() throws {
    try makeRepository("personal")
    try git(local, "switch", "-c", "feature/notes")
    let feature = try git(local, "rev-parse", "HEAD")
    let dirtyFile = local.appendingPathComponent("draft")
    try "private".write(to: dirtyFile, atomically: true, encoding: .utf8)
    try git(remote, "branch", "master")
    try git(remote, "branch", "develop")
    try git(remote, "symbolic-ref", "HEAD", "refs/heads/master")
    _ = try advanceRemote("master")
    let main = try advanceRemote("main")
    try git(local, "fetch", "origin", "refs/heads/master:refs/remotes/origin/master")
    try git(local, "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/master")
    try git(local, "symbolic-ref", "refs/projectshelf/primary/origin", "refs/remotes/origin/master")
    XCTAssertEqual(try current().syncBranch, "main")
    XCTAssertTrue(try LocalEngine.update(current()))
    XCTAssertEqual(try current().syncBranch, "main")
    XCTAssertThrowsError(try git(local, "rev-parse", "--verify", "refs/heads/master"))
    XCTAssertEqual(try git(local, "rev-parse", "main"), main)
    try git(remote, "symbolic-ref", "HEAD", "refs/heads/develop")
    XCTAssertFalse(try LocalEngine.update(current()))
    XCTAssertThrowsError(try git(local, "rev-parse", "--verify", "refs/heads/develop"))

    // The old main tracking ref is still present after the upstream deletes that branch.
    try git(remote, "update-ref", "-d", "refs/heads/main")
    let latestMaster = try advanceRemote("master")
    try LocalEngine.update(current())
    XCTAssertEqual(try current().syncBranch, "master")
    XCTAssertEqual(try git(local, "rev-parse", "master"), latestMaster)
    XCTAssertEqual(try git(local, "rev-parse", "main"), main)
    XCTAssertEqual(try git(local, "rev-parse", "HEAD"), feature)
    XCTAssertEqual(try String(contentsOf: dirtyFile, encoding: .utf8), "private")
    try git(remote, "update-ref", "-d", "refs/heads/master")
    XCTAssertThrowsError(try LocalEngine.update(current())) { error in
      XCTAssertTrue(error.localizedDescription.contains("neither main nor master"))
    }
    XCTAssertEqual(try git(local, "rev-parse", "HEAD"), feature)
  }

  func testPrimaryRefsCannotRedirectSyncIntoAFeatureBranch() throws {
    try makeRepository("tools")
    try git(local, "switch", "-c", "feature/work")
    let original = try git(local, "rev-parse", "HEAD")
    _ = try advanceRemote()
    let selected = try current()
    try git(local, "symbolic-ref", "refs/remotes/origin/main", "refs/heads/feature/work")
    XCTAssertThrowsError(try LocalEngine.update(selected))
    XCTAssertEqual(try git(local, "rev-parse", "feature/work"), original)
    try git(local, "update-ref", "--no-deref", "refs/remotes/origin/main", original)
    try git(local, "symbolic-ref", "refs/heads/main", "refs/heads/feature/work")
    XCTAssertThrowsError(try LocalEngine.update(selected))
    XCTAssertEqual(try git(local, "rev-parse", "feature/work"), original)
  }

  func testPrimaryTrackingRemoteWinsOverOriginAndFeatureTracking() throws {
    try makeRepository("tools")
    try git(local, "remote", "rename", "origin", "source")
    let other = sandbox.appendingPathComponent("other.git")
    try git(sandbox, "init", "--bare", "-b", "feature/book", other.path)
    try git(local, "remote", "add", "origin", other.path)
    try git(local, "switch", "-c", "feature/book")
    try git(local, "push", "-u", "origin", "feature/book")
    let feature = try git(local, "rev-parse", "HEAD")
    let start = try current()
    XCTAssertEqual(start.syncRemote, "source")
    XCTAssertEqual(start.upstream, "source/main")
    let latest = try advanceRemote()
    try LocalEngine.update(start)
    XCTAssertEqual(try git(local, "rev-parse", "main"), latest)
    XCTAssertEqual(try git(local, "rev-parse", "HEAD"), feature)
    XCTAssertThrowsError(try git(local, "rev-parse", "--verify", "origin/main"))
  }

  func testArchivedGitCheckoutRemainsReadOnly() throws {
    try makeRepository("Beamery/tool")
    let before = try git(local, "rev-parse", "origin/main")
    _ = try advanceRemote()
    let row = try current()
    XCTAssertTrue(row.isArchive)
    XCTAssertFalse(row.canFetch)
    XCTAssertThrowsError(try LocalEngine.fetch(row))
    XCTAssertThrowsError(try LocalEngine.update(row))
    XCTAssertEqual(try git(local, "rev-parse", "origin/main"), before)
  }
}
