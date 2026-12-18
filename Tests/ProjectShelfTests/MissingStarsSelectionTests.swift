import Combine
import Foundation
import XCTest

@testable import ProjectShelf

final class MissingStarsSelectionTests: XCTestCase {
  private func star(_ slug: String, excluded: Bool = false) -> RemoteProject {
    RemoteProject(
      slug: slug, description: "", language: nil, topics: [], source: "Starred",
      excluded: excluded, archived: false)
  }

  @MainActor
  private func awaitIdle(_ store: ShelfStore) async {
    let idle = expectation(description: "Store completes the requested operation")
    let subscription = store.$busy.filter { !$0 }.prefix(1).sink { _ in idle.fulfill() }
    await fulfillment(of: [idle], timeout: 12)
    subscription.cancel()
  }

  @MainActor
  func testCompletedCloneAppearsInLibraryWhileNextTransferIsRunning() async throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let root = base.appendingPathComponent("Projects", isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }
    let stars = ["org/ready", "org/unavailable", "org/active", "org/unchecked", "another/ready"].map
    { star($0) }
    let dataURL = base.appendingPathComponent("Library.json")
    var data = CatalogData()
    data.catalogs["Starred"] = stars
    data.catalogDates["Starred"] = Date()
    try data.write(to: dataURL)
    let store = ShelfStore(
      root: root, dataURL: dataURL, snapshotURL: base.appendingPathComponent("inventory.json"))
    store.start()
    await awaitIdle(store)

    let selected = Array(stars.prefix(3))
    let transferStarted = expectation(description: "Third transfer is held")
    let progressPublished = expectation(
      description: "Store exposes both settled transfers and the third repository")
    let subscription = store.$cloneProgress.compactMap { $0 }
      .filter { $0.completed == 2 && $0.activeSlug == stars[2].slug }
      .prefix(1).sink { _ in progressPublished.fulfill() }
    let releaseTransfer = DispatchSemaphore(value: 0)
    store.cloneSelectedStars(selected, in: root) { executable, args, _ in
      XCTAssertEqual(executable, "gh")
      switch args[2] {
      case "github.com/org/unavailable":
        throw ShelfError("Fixture upstream unavailable")
      case "github.com/org/active":
        transferStarted.fulfill()
        guard releaseTransfer.wait(timeout: .now() + 20) == .success else {
          throw ShelfError("Timed out waiting for live progress assertions")
        }
      case "github.com/org/ready":
        break
      default:
        XCTFail("Unselected repository reached transfer: " + args[2])
        throw ShelfError("Unexpected transfer")
      }
      _ = try Shell.run("git", ["init", "-q", args[3]])
      _ = try Shell.run(
        "git", ["-C", args[3], "remote", "add", "origin", "https://" + args[2] + ".git"])
      return ""
    }
    await fulfillment(of: [transferStarted, progressPublished], timeout: 10)
    subscription.cancel()
    XCTAssertTrue(store.busy)
    let progress = store.cloneProgress
    XCTAssertEqual(progress?.total, 3)
    XCTAssertEqual(progress?.completed, 2)
    XCTAssertEqual(progress?.activeSlug, "org/active")
    XCTAssertEqual(progress?.selectedIDs, Set(selected.map(\.id)))
    XCTAssertTrue(
      progress?.failures["org/unavailable"]?.contains("Fixture upstream unavailable") == true)
    XCTAssertFalse(progress?.isReconciling ?? true)
    XCTAssertEqual(store.locals.compactMap(\.githubSlug), ["org/ready"])
    XCTAssertEqual(store.locals.first?.finderTags, ["DevX"])
    XCTAssertNotNil(store.match(stars[0]))
    XCTAssertEqual(store.match(stars[4])?.githubSlug, "org/ready")
    XCTAssertNil(store.match(stars[1]))
    XCTAssertEqual(
      store.eligibleMissingStars.map(\.id), ["org/unavailable", "org/active", "org/unchecked"])

    releaseTransfer.signal()
    await awaitIdle(store)
    XCTAssertNil(store.cloneProgress)
    XCTAssertEqual(store.lastCloneReport?.cloned, ["org/ready", "org/active"])
    XCTAssertEqual(store.eligibleMissingStars.map(\.id), ["org/unavailable", "org/unchecked"])
  }

  @MainActor
  func testFinderWarningsDoNotTurnSuccessfulClonesIntoFailedClones() async throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      .resolvingSymlinksInPath()
    defer { try? FileManager.default.removeItem(at: base) }
    let root = base.appendingPathComponent("Projects")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let catalog = base.appendingPathComponent("Library.json")
    let repo = RemoteProject(
      slug: "org/assistant", description: "First line\nSecond line", language: "Python",
      topics: ["llm", "search"], source: "Starred", excluded: false, archived: false)
    var data = CatalogData()
    data.catalogs["Starred"] = [repo]
    data.catalogDates["Starred"] = Date()
    try data.write(to: catalog)
    let store = ShelfStore(
      root: root, dataURL: catalog, snapshotURL: base.appendingPathComponent("cache"),
      finderWriter: { metadata, project in
        XCTAssertEqual(project.githubSlug, repo.slug)
        XCTAssertEqual(metadata.tags, ["LLM/RAG"])
        XCTAssertEqual(metadata.description, "First line Second line")
        throw ShelfError("Finder permission denied")
      })
    store.start()
    await awaitIdle(store)
    store.cloneSelectedStars([repo], in: root) { _, args, _ in
      _ = try Shell.run("git", ["init", "-q", args[3]])
      _ = try Shell.run(
        "git", ["-C", args[3], "remote", "add", "origin", "https://" + args[2] + ".git"])
      return ""
    }
    await awaitIdle(store)
    let report = try XCTUnwrap(store.lastCloneReport)
    XCTAssertEqual(report.cloned, [repo.slug])
    XCTAssertTrue(report.failures.isEmpty)
    XCTAssertTrue(report.finderWarnings.first?.contains("Finder permission denied") == true)
    XCTAssertTrue(store.eligibleMissingStars.isEmpty)
  }

  @MainActor
  func testStarMatchesTheCheckoutAtItsDestinationEvenWithAForkOrigin() async throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let root = base.appendingPathComponent("Projects")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }
    let checkout = root.appendingPathComponent("paperclip")
    _ = try Shell.run("git", ["init", "-q", checkout.path])
    _ = try Shell.run(
      "git",
      [
        "-C", checkout.path, "remote", "add", "origin", "https://github.com/me/paperclip.git",
      ])
    let link = root.appendingPathComponent("orphan")
    try fm.createSymbolicLink(at: link, withDestinationURL: base.appendingPathComponent("absent"))
    let stars = ["original/paperclip", "org/orphan", "org/ready"].map { star($0) }
    let dataURL = base.appendingPathComponent("Library.json")
    var state = CatalogData()
    state.catalogs["Starred"] = stars
    state.catalogDates["Starred"] = Date()
    try state.write(to: dataURL)
    let store = ShelfStore(
      root: root, dataURL: dataURL, snapshotURL: base.appendingPathComponent("cache"))
    store.start()
    await awaitIdle(store)
    XCTAssertEqual(store.match(stars[0])?.githubSlug, "me/paperclip")
    XCTAssertNil(store.occupiedDestination(for: stars[0]))
    XCTAssertNil(store.match(stars[1]))
    XCTAssertEqual(store.occupiedDestination(for: stars[1])?.path, link.path)
    XCTAssertEqual(store.eligibleMissingStars.map(\.id), ["org/ready"])

    try fm.removeItem(at: link)
    store.scan()
    await awaitIdle(store)
    XCTAssertEqual(store.eligibleMissingStars.map(\.id), ["org/orphan", "org/ready"])
  }

  @MainActor
  func testStarSyncFetchesExistingForkWithCurrentCacheAndLeavesMissingStarsForReview() async throws
  {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let root = base.appendingPathComponent("Projects")
    let checkout = root.appendingPathComponent("paperclip")
    let origin = base.appendingPathComponent("remote.git")
    try fm.createDirectory(at: checkout, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }
    @discardableResult func git(_ directory: URL, _ args: String...) throws -> String {
      try Shell.run(
        "git",
        [
          "-c", "user.name=Shelf Test", "-c", "user.email=shelf@example.invalid",
          "-c", "commit.gpgsign=false", "-C", directory.path,
        ] + args
      ).trimmingCharacters(in: .newlines)
    }
    try git(base, "init", "--bare", "-b", "main", origin.path)
    try git(checkout, "init", "-b", "main")
    try git(checkout, "commit", "--allow-empty", "-m", "Initial")
    let forkURL = "https://github.com/me/paperclip.git"
    try git(checkout, "config", "url." + origin.path + ".insteadOf", forkURL)
    try git(checkout, "remote", "add", "origin", forkURL)
    try git(checkout, "push", "-u", "origin", "main")
    try git(checkout, "switch", "-c", "feature")
    let originalHead = try git(checkout, "rev-parse", "HEAD")
    let newer = try git(
      origin, "commit-tree", originalHead + "^{tree}", "-p", originalHead, "-m", "Incoming")
    try git(origin, "update-ref", "refs/heads/main", newer, originalHead)
    let store = ShelfStore(
      root: root, dataURL: base.appendingPathComponent("catalog"),
      snapshotURL: base.appendingPathComponent("cache"))

    store.syncStars { exe, args, _ in
      XCTAssertEqual(exe, "gh")
      XCTAssertEqual(args.first, "api")
      return ["original/paperclip", "other/paperclip", "original/absent"].map {
        "{\"full_name\":\"\($0)\",\"size\":1,\"fork\":false,\"archived\":false}"
      }.joined(separator: "\n")
    }
    await awaitIdle(store)
    XCTAssertNil(store.message)
    XCTAssertEqual(try git(checkout, "rev-parse", "main"), newer)
    XCTAssertEqual(try git(checkout, "rev-parse", "HEAD"), originalHead)
    XCTAssertEqual(try git(checkout, "branch", "--show-current"), "feature")
    XCTAssertEqual(try git(checkout, "config", "remote.origin.url"), forkURL)
    XCTAssertEqual(store.eligibleMissingStars.map(\.id), ["original/absent"])
    XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("absent").path))
    XCTAssertTrue(store.lastStarSyncSummary?.hasPrefix("Synced 1 ") == true)
    let run = try XCTUnwrap(store.upstreamRun)
    XCTAssertFalse(run.isRunning)
    XCTAssertNil(run.issue)
    XCTAssertEqual(run.total, 3)
    XCTAssertEqual(run.completed, 3)
    let updated = try XCTUnwrap(run.results.first { $0.status == .updated })
    XCTAssertEqual(updated.path, store.locals.first?.path)
    XCTAssertEqual(updated.name, "me/paperclip")
    let skipped = run.results.filter { $0.status == .skipped }
    XCTAssertEqual(skipped.count, 2)
    let duplicate = try XCTUnwrap(skipped.first { $0.name == "other/paperclip" })
    XCTAssertEqual(duplicate.path, updated.path)
    XCTAssertTrue(duplicate.reason?.contains("already included") == true)
    let missing = try XCTUnwrap(skipped.first { $0.name == "original/absent" })
    XCTAssertTrue(missing.reason?.contains("Missing stars") == true)
  }

  @MainActor
  func testReviewedSubsetClonesThenRefreshesMissingStarsAfterPartialFailure() async throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      .resolvingSymlinksInPath()
    defer { try? fm.removeItem(at: base) }
    let root = base.appendingPathComponent("Projects", isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    let dataURL = base.appendingPathComponent("Library.json")
    let stars = [
      star("org/fail"), star("org/later"), star("org/keep"), star("org/excluded", excluded: true),
      star("ORG/KEEP"), star("org/preexisting"),
    ]
    let existing = root.appendingPathComponent("renamed")
    _ = try Shell.run("git", ["init", "-q", existing.path])
    _ = try Shell.run(
      "git", ["-C", existing.path, "remote", "add", "origin", "git@github.com:org/preexisting.git"])
    var state = CatalogData()
    state.catalogs["Starred"] = stars
    state.catalogDates["Starred"] = Date()
    try state.write(to: dataURL)

    let store = ShelfStore(
      root: root, dataURL: dataURL, snapshotURL: base.appendingPathComponent("cache.json"))
    store.start()
    await awaitIdle(store)
    var review = MissingStarsSelection(store.eligibleMissingStars)
    XCTAssertEqual(review.selected.map(\.id), ["org/fail", "org/later", "org/keep"])
    review.selectedIDs.remove("org/later")
    store.cloneSelectedStars(review.selected, in: base) { _, _, _ in
      XCTFail("A changed library reached the transfer step")
      return ""
    }
    XCTAssertFalse(store.busy)
    XCTAssertNotNil(store.message)
    store.message = nil

    store.cloneSelectedStars(review.selected, in: root) { _, args, _ in
      if args[2] == "github.com/org/fail" { throw ShelfError("Fixture unavailable") }
      XCTAssertEqual(args[2], "github.com/org/keep")
      _ = try Shell.run("git", ["init", "-q", args[3]])
      _ = try Shell.run(
        "git", ["-C", args[3], "remote", "add", "origin", "https://" + args[2] + ".git"])
      return ""
    }
    await awaitIdle(store)
    XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path).sorted(), ["keep", "renamed"])
    let report = try XCTUnwrap(store.lastCloneReport)
    XCTAssertEqual(report.cloned, ["org/keep"])
    XCTAssertEqual(report.failures.count, 1)
    XCTAssertTrue(report.failures[0].contains("org/fail"))
    XCTAssertTrue(report.unstarted.isEmpty)
    XCTAssertEqual(report.total, 2)
    XCTAssertEqual(store.eligibleMissingStars.map(\.id), ["org/fail", "org/later"])

    review.selectedIDs.removeAll()
    store.cloneSelectedStars(review.selected, in: root)
    XCTAssertFalse(store.busy)
    XCTAssertEqual(store.lastCloneReport?.id, report.id)
  }
}
