import Combine
import Foundation
import XCTest

@testable import ProjectShelf

final class UpstreamProgressTests: XCTestCase {
  private struct Library {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      .resolvingSymlinksInPath()
    var root: URL { base.appendingPathComponent("Projects") }

    init() throws {
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    @MainActor func store() -> ShelfStore {
      ShelfStore(
        root: root, dataURL: base.appendingPathComponent("catalog.json"),
        snapshotURL: base.appendingPathComponent("inventory.json"))
    }

    func addPendingRepo(_ name: String) throws {
      let checkout = root.appendingPathComponent(name)
      func git(_ args: String...) throws -> String {
        try Shell.run(
          "git",
          [
            "-C", checkout.path, "-c", "user.name=Shelf", "-c", "user.email=shelf@example.invalid",
            "-c", "commit.gpgsign=false",
          ] + args
        ).trimmingCharacters(in: .whitespacesAndNewlines)
      }
      try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: false)
      _ = try git("init", "-q", "-b", "main")
      _ = try git("commit", "-q", "--allow-empty", "-m", "Initial")
      _ = try git("remote", "add", "origin", base.appendingPathComponent("origin.git").path)
      let next = try git("commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "Pending change")
      _ = try git("update-ref", "refs/remotes/origin/main", next)
    }

    func publishPendingCommit(from name: String) throws {
      let remote = base.appendingPathComponent("origin.git").path
      let checkout = root.appendingPathComponent(name).path
      _ = try Shell.run("git", ["init", "--bare", "-q", "-b", "main", remote])
      _ = try Shell.run(
        "git", ["-C", checkout, "push", "origin", "refs/remotes/origin/main:refs/heads/main"])
    }
  }

  @MainActor
  private func waitForIdle(_ store: ShelfStore) async {
    let idle = expectation(description: "Store completes the operation")
    let watcher = store.$busy.filter { !$0 }.prefix(1).sink { _ in idle.fulfill() }
    await fulfillment(of: [idle], timeout: 20)
    watcher.cancel()
  }

  @MainActor
  func testFinishedUpdateLeavesPendingListWhileOtherUpdatesRunAndStopAccountsForEveryRepo()
    async throws
  {
    let library = try Library()
    defer { try? FileManager.default.removeItem(at: library.base) }
    let names = (1...7).map { "project-\($0)" }
    for name in names { try library.addPendingRepo(name) }
    let store = library.store()
    store.start()
    await waitForIdle(store)
    let candidates = store.locals.filter(\.canUpdate)
    XCTAssertEqual(candidates.map(\.name), names)
    let firstGroup = expectation(description: "Four named updates are in progress")
    let nextGroup = expectation(description: "One update finished and a fifth started")
    var observedActive = Set<String>()
    var watchers = Set<AnyCancellable>()
    store.$upstreamRun.compactMap { $0 }.sink { run in
      XCTAssertLessThanOrEqual(run.active.count, 4)
      observedActive.formUnion(run.active.map(\.name))
    }.store(in: &watchers)
    store.$upstreamRun.compactMap { $0 }
      .filter { Set($0.active.map(\.name)) == Set(names.prefix(4)) }
      .prefix(1).sink { _ in firstGroup.fulfill() }.store(in: &watchers)
    store.$upstreamRun.compactMap { $0 }
      .filter {
        $0.results.contains { $0.name == names[0] && $0.status == .updated }
          && $0.active.contains { $0.name == names[4] }
      }
      .prefix(1).sink { _ in nextGroup.fulfill() }.store(in: &watchers)

    let first = DispatchSemaphore(value: 0)
    let remaining = DispatchSemaphore(value: 0)
    let failure = "The fixture upstream returned an error for " + names[2]
    store.updateEligible(candidates) { project in
      let gate = project.name == names[0] ? first : remaining
      guard gate.wait(timeout: .now() + 30) == .success else {
        throw ShelfError("Timed out waiting for the test to release " + project.name)
      }
      if project.name == names[2] { throw ShelfError(failure) }
      if project.name == names[1] {
        _ = try Shell.run(
          "git", ["-C", project.path, "update-ref", "refs/remotes/origin/main", "HEAD"])
        return false
      }
      _ = try Shell.run(
        "git", ["-C", project.path, "merge", "--ff-only", "refs/remotes/origin/main"])
      return true
    }
    await fulfillment(of: [firstGroup], timeout: 10)
    first.signal()
    await fulfillment(of: [nextGroup], timeout: 10)

    XCTAssertTrue(store.busy)
    XCTAssertEqual(store.upstreamRun?.total, names.count)
    XCTAssertEqual(store.upstreamRun?.completed, 1)
    XCTAssertEqual(store.upstreamRun?.isRunning, true)
    XCTAssertEqual(Set(store.locals.filter(\.canUpdate).map(\.name)), Set(names.dropFirst()))
    XCTAssertEqual(store.locals.first { $0.name == names[0] }?.behind, 0)

    store.stopChecking()
    XCTAssertEqual(store.upstreamRun?.stopRequested, true)
    for _ in 0..<4 { remaining.signal() }
    await waitForIdle(store)

    let run = try XCTUnwrap(store.upstreamRun)
    XCTAssertFalse(run.isRunning)
    XCTAssertTrue(run.active.isEmpty)
    XCTAssertEqual(run.completed, names.count)
    XCTAssertEqual(Set(run.results.map(\.path)), Set(candidates.map(\.path)))
    XCTAssertEqual(run.results.count, names.count)
    XCTAssertEqual(observedActive, Set(names.prefix(5)))
    XCTAssertEqual(
      Set(run.results.filter { $0.status == .updated }.map(\.name)), [names[0], names[3], names[4]])
    XCTAssertEqual(run.results.first { $0.name == names[1] }?.status, .current)
    XCTAssertEqual(run.results.first { $0.name == names[2] }?.status, .failed)
    XCTAssertTrue(run.results.first { $0.name == names[2] }?.reason?.contains(failure) == true)
    let skipped = run.results.filter { $0.status == .skipped }
    XCTAssertEqual(Set(skipped.map(\.name)), Set(names.suffix(2)))
    for row in skipped {
      XCTAssertTrue(row.reason?.localizedCaseInsensitiveContains("stop") == true, row.name)
    }
  }

  @MainActor
  func testEveryFailureRetainsItsRepositoryAndFullReasonBeyondTheFirstTwelve() async throws {
    let library = try Library()
    defer { try? FileManager.default.removeItem(at: library.base) }
    let store = library.store()
    let candidates = (1...15).map { index in
      let name = "unavailable-\(index)"
      return LocalProject(
        path: library.root.appendingPathComponent(name).path, name: name, collection: "Projects",
        isGit: true, isArchive: false, branch: "main", upstream: "origin/main", behind: 1,
        syncRemote: "origin", syncBranch: "main")
    }
    func reason(_ name: String) -> String {
      "Cannot fetch \(name). " + String(repeating: "Remote diagnostic. ", count: 20)
        + "End of \(name)."
    }
    store.updateEligible(candidates) { project in throw ShelfError(reason(project.name)) }
    await waitForIdle(store)
    let run = try XCTUnwrap(store.upstreamRun)
    XCTAssertEqual(run.total, candidates.count)
    XCTAssertEqual(run.completed, candidates.count)
    XCTAssertEqual(run.results.count, candidates.count)
    for project in candidates {
      let result = try XCTUnwrap(run.results.first { $0.path == project.path })
      XCTAssertEqual(result.name, project.name)
      XCTAssertEqual(result.status, .failed)
      XCTAssertTrue(result.reason?.contains(reason(project.name)) == true, project.name)
    }
  }

  @MainActor
  func testReviewAndRuntimeProtectionsAppearAsIndividualSkippedResults() async throws {
    let library = try Library()
    defer { try? FileManager.default.removeItem(at: library.base) }
    let store = library.store()
    func pending(_ name: String) -> LocalProject {
      LocalProject(
        path: library.root.appendingPathComponent(name).path, name: name, collection: "Projects",
        isGit: true, isArchive: false, branch: "main", upstream: "origin/main", behind: 1,
        syncRemote: "origin", syncBranch: "main")
    }
    var archive = pending("archive")
    archive.isArchive = true
    var diverged = pending("diverged")
    diverged.ahead = 2
    let guarded = pending("changed-after-review")
    let reason = "Uncommitted changes appeared in main after review."
    store.updateEligible([archive, diverged, guarded]) { project in
      XCTAssertEqual(project.path, guarded.path)
      throw UpstreamSkipError(reason: reason)
    }
    await waitForIdle(store)
    let run = try XCTUnwrap(store.upstreamRun)
    XCTAssertEqual(run.total, 3)
    XCTAssertEqual(run.completed, 3)
    XCTAssertTrue(run.results.allSatisfy { $0.status == .skipped })
    XCTAssertTrue(
      run.results.first { $0.path == archive.path }?.reason?.localizedCaseInsensitiveContains(
        "archiv") == true)
    let divergedReason = try XCTUnwrap(run.results.first { $0.path == diverged.path }?.reason)
    XCTAssertTrue(divergedReason.contains("2 ahead"))
    XCTAssertTrue(divergedReason.contains("1 behind"))
    XCTAssertEqual(run.results.first { $0.path == guarded.path }?.reason, reason)
  }

  @MainActor
  func testCheckUpstreamsPublishesTheNewPendingCountAndACheckedResult() async throws {
    let library = try Library()
    defer { try? FileManager.default.removeItem(at: library.base) }
    try library.addPendingRepo("checked")
    let path = library.root.appendingPathComponent("checked").path
    try library.publishPendingCommit(from: "checked")
    _ = try Shell.run("git", ["-C", path, "update-ref", "refs/remotes/origin/main", "HEAD"])
    let localCommit = try Shell.run("git", ["-C", path, "rev-parse", "HEAD"])
    let store = library.store()
    store.start()
    await waitForIdle(store)
    let checkout = try XCTUnwrap(store.locals.first)
    XCTAssertEqual(checkout.behind, 0)
    store.checkUpstreams([checkout])
    await waitForIdle(store)

    let run = try XCTUnwrap(store.upstreamRun)
    XCTAssertEqual(run.total, 1)
    XCTAssertEqual(run.results.count, 1)
    XCTAssertEqual(run.results.first?.status, .checked)
    XCTAssertEqual(run.results.first?.path, checkout.path)
    XCTAssertEqual(store.locals.first?.behind, 1)
    XCTAssertEqual(store.locals.first?.canUpdate, true)
    XCTAssertNotNil(store.checkedAt(checkout))
    XCTAssertEqual(try Shell.run("git", ["-C", path, "rev-parse", "HEAD"]), localCommit)
  }

  @MainActor
  func testSyncHonorsFinderPreferenceAndBackfillUsesTheCheckoutOrigin() async throws {
    let library = try Library()
    defer { try? FileManager.default.removeItem(at: library.base) }
    try library.addPendingRepo("tool")
    let checkout = library.root.appendingPathComponent("tool")
    _ = try Shell.run(
      "git", ["-C", checkout.path, "remote", "set-url", "origin", "git@github.com:mine/tool.git"])
    let catalog = library.base.appendingPathComponent("catalog.json")
    let remote = RemoteProject(
      slug: "mine/tool", description: "A useful terminal tool", language: "Go", topics: ["cli"],
      source: "Personal", excluded: false, archived: false)
    let other = RemoteProject(
      slug: "other/tool", description: "Another app", language: "Python", topics: ["llm"],
      source: "Starred", excluded: false, archived: false)
    var state = CatalogData()
    state.catalogs = ["Starred": [other], "Personal": [remote]]
    try state.write(to: catalog)
    let store = ShelfStore(
      root: library.root, dataURL: catalog,
      snapshotURL: library.base.appendingPathComponent("cache"),
      finderLookup: { slug in
        XCTAssertEqual(slug, remote.slug)
        return remote
      },
      finderWriter: { details, project in
        XCTAssertEqual(details.tags, ["Command Line"])
        XCTAssertEqual(details.description, remote.description)
        return try FinderMetadata.fillMissing(details, for: project) { _, text in text }
      })
    store.start()
    await waitForIdle(store)
    let project = try XCTUnwrap(store.locals.first)
    let notes = ProjectMetadata(tags: ["Private"], description: "Keep inside Shelf")
    try store.save(notes, for: project)
    store.fillFinderOnSync = false
    store.updateEligible([project]) { _ in true }
    await waitForIdle(store)
    XCTAssertTrue(try XCTUnwrap(store.locals.first).finderTags.isEmpty)
    store.fillFinderOnSync = true
    store.updateEligible([project]) { _ in true }
    await waitForIdle(store)
    let synced = try XCTUnwrap(store.locals.first)
    XCTAssertEqual(synced.finderTags, ["Command Line"])
    XCTAssertEqual(synced.finderDescription, remote.description)
    XCTAssertEqual(store.meta(synced), notes)
    XCTAssertFalse(store.canFillFinderDetails(synced))
    store.scan()
    await waitForIdle(store)
    store.fillFinderDetails(store.locals)
    await waitForIdle(store)
    let repaired = try XCTUnwrap(store.locals.first)
    XCTAssertEqual(repaired.finderDescription, remote.description)
    XCTAssertEqual(store.meta(repaired), notes)
    XCTAssertTrue(store.activity.contains("1 comment added"))
  }

  @MainActor
  func testFailedUpdateLeavesTheReadyQueueAndOnlyAnExplicitRetryRunsIt() async throws {
    let library = try Library()
    defer { try? FileManager.default.removeItem(at: library.base) }
    for name in ["failed", "ready", "diverged"] { try library.addPendingRepo(name) }
    let divergentPath = library.root.appendingPathComponent("diverged").path
    _ = try Shell.run(
      "git",
      [
        "-C", divergentPath, "-c", "user.name=Shelf", "-c", "user.email=shelf@example.invalid",
        "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "Unpushed local work",
      ])
    let store = library.store()
    store.start()
    await waitForIdle(store)
    let failed = try XCTUnwrap(store.locals.first { $0.name == "failed" })
    store.updateEligible([failed])
    await waitForIdle(store)

    let firstResult = try XCTUnwrap(store.upstreamRun?.results.first)
    XCTAssertEqual(firstResult.status, .failed)
    let failure = try XCTUnwrap(store.syncFailure(for: failed))
    XCTAssertFalse(failure.isEmpty)
    XCTAssertEqual(failure, firstResult.reason)
    let queue = store.branchQueue(store.locals)
    XCTAssertEqual(queue.ready.map(\.name), ["ready"])
    XCTAssertEqual(queue.retry.map(\.name), ["failed"])
    XCTAssertEqual(queue.skipped.map(\.name), ["diverged"])
    store.updateEligible(store.locals) { project in
      XCTAssertEqual(project.name, "ready")
      throw UpstreamSkipError(reason: "Ready checkout changed after review.")
    }
    await waitForIdle(store)
    XCTAssertEqual(store.syncFailure(for: failed), failure)
    XCTAssertNil(store.syncFailure(for: try XCTUnwrap(store.locals.first { $0.name == "ready" })))

    store.checkUpstreams([failed])
    await waitForIdle(store)
    XCTAssertEqual(store.upstreamRun?.results.first?.status, .failed)
    try library.publishPendingCommit(from: "failed")
    store.checkUpstreams([failed])
    await waitForIdle(store)
    XCTAssertEqual(store.upstreamRun?.results.first?.status, .checked)
    XCTAssertEqual(store.locals.first { $0.name == "failed" }?.behind, 1)
    XCTAssertEqual(store.syncFailure(for: failed), failure)
    XCTAssertEqual(store.branchQueue(store.locals).retry.map(\.name), ["failed"])
    store.retryFailedUpdates(store.locals) { project in
      XCTAssertEqual(project.name, "failed")
      return try LocalEngine.update(project)
    }
    await waitForIdle(store)

    let refreshed = try XCTUnwrap(store.locals.first { $0.name == "failed" })
    XCTAssertEqual(refreshed.behind, 0)
    XCTAssertNil(store.syncFailure(for: refreshed))
    XCTAssertEqual(
      store.upstreamRun?.results.filter { $0.status == .updated }.map(\.path), [failed.path])
    XCTAssertTrue(store.branchQueue(store.locals).retry.isEmpty)
    XCTAssertEqual(store.branchQueue(store.locals).ready.map(\.name), ["ready"])
    let reopened = library.store()
    reopened.start()
    await waitForIdle(reopened)
    XCTAssertNil(
      reopened.syncFailure(for: try XCTUnwrap(reopened.locals.first { $0.name == "failed" })))
  }

  @MainActor
  func testFailureSurvivesScanAndRelaunchAndStaysWithItsOriginalUpstream() async throws {
    let library = try Library()
    defer { try? FileManager.default.removeItem(at: library.base) }
    try library.addPendingRepo("tracked")
    let catalog = library.base.appendingPathComponent("catalog.json")
    let legacy = """
      {"metadata":{"notes":{"tags":["Work"],"description":"Keep this annotation"}},
       "catalogs":{},"catalogDates":{},"fetched":{"previous":0}}
      """
    try Data(legacy.utf8).write(to: catalog)
    let first = library.store()
    first.start()
    await waitForIdle(first)
    let checkout = try XCTUnwrap(first.locals.first)
    let reason = "Upstream could not authenticate this checkout."
    first.updateEligible([checkout]) { _ in throw ShelfError(reason) }
    await waitForIdle(first)
    _ = try Shell.run("git", ["-C", checkout.path, "switch", "-c", "feature"])
    first.scan()
    await waitForIdle(first)
    XCTAssertEqual(first.syncFailure(for: try XCTUnwrap(first.locals.first)), reason)

    let reopened = library.store()
    reopened.start()
    await waitForIdle(reopened)
    let saved = try CatalogData.read(at: catalog)
    XCTAssertEqual(saved.metadata["notes"]?.description, "Keep this annotation")
    XCTAssertNotNil(saved.fetched["previous"])
    XCTAssertEqual(reopened.branchQueue(reopened.locals).retry.map(\.path), [checkout.path])
    XCTAssertEqual(reopened.syncFailure(for: try XCTUnwrap(reopened.locals.first)), reason)
    let replacement = library.base.appendingPathComponent("replacement.git").path
    _ = try Shell.run("git", ["-C", checkout.path, "remote", "set-url", "origin", replacement])
    reopened.scan()
    await waitForIdle(reopened)

    let moved = try XCTUnwrap(reopened.locals.first)
    XCTAssertEqual(moved.path, checkout.path)
    XCTAssertNil(reopened.syncFailure(for: moved))
    let newQueue = reopened.branchQueue([moved])
    XCTAssertTrue(newQueue.retry.isEmpty)
    XCTAssertEqual(newQueue.ready.map(\.path), [checkout.path])
  }

  @MainActor
  func testSuccessfulCheckClearsAPreviousCheckFailureWhileTheBranchStillNeedsUpdating() async throws
  {
    let library = try Library()
    defer { try? FileManager.default.removeItem(at: library.base) }
    try library.addPendingRepo("recovering")
    let store = library.store()
    store.start()
    await waitForIdle(store)
    let project = try XCTUnwrap(store.locals.first)
    store.checkUpstreams([project])
    await waitForIdle(store)
    XCTAssertEqual(store.upstreamRun?.results.first?.status, .failed)
    XCTAssertNotNil(store.syncFailure(for: project))

    try library.publishPendingCommit(from: project.name)
    store.checkUpstreams([project])
    await waitForIdle(store)
    let refreshed = try XCTUnwrap(store.locals.first)
    XCTAssertEqual(store.upstreamRun?.results.first?.status, .checked)
    XCTAssertEqual(refreshed.behind, 1)
    XCTAssertNil(store.syncFailure(for: refreshed))
    let queue = store.branchQueue([refreshed])
    XCTAssertTrue(queue.retry.isEmpty)
    XCTAssertEqual(queue.ready.map(\.path), [project.path])
  }

  @MainActor
  func testLocalOnlySurvivesRelaunchAndSuppressesSyncUntilRestored() async throws {
    let library = try Library()
    defer { try? FileManager.default.removeItem(at: library.base) }
    try library.addPendingRepo("retired")
    let store = library.store()
    store.start()
    await waitForIdle(store)
    let checkout = try XCTUnwrap(store.locals.first)
    store.updateEligible([checkout])
    await waitForIdle(store)
    let originalFailure = try XCTUnwrap(store.syncFailure(for: checkout))
    store.setLocalOnly(true, for: checkout)
    XCTAssertTrue(store.isLocalOnly(checkout))

    let reopened = library.store()
    reopened.start()
    await waitForIdle(reopened)
    let local = try XCTUnwrap(reopened.locals.first)
    XCTAssertEqual(local.path, checkout.path)
    XCTAssertTrue(reopened.isLocalOnly(local))
    let queue = reopened.branchQueue([local])
    XCTAssertTrue(queue.ready.isEmpty)
    XCTAssertTrue(queue.retry.isEmpty)
    reopened.updateEligible([local]) { _ in
      XCTFail("A local-only checkout reached the normal update worker.")
      return true
    }
    await waitForIdle(reopened)
    reopened.retryFailedUpdates([local]) { _ in
      XCTFail("A local-only checkout reached the retry worker.")
      return true
    }
    await waitForIdle(reopened)

    reopened.checkUpstreams([local])
    await waitForIdle(reopened)
    XCTAssertFalse(
      reopened.upstreamRun?.results.contains { $0.status == .checked || $0.status == .failed }
        == true)
    reopened.syncStars { executable, args, _ in
      XCTAssertEqual(executable, "gh")
      XCTAssertEqual(args.first, "api")
      return #"{"full_name":"example/retired","size":1,"fork":false,"archived":false}"#
    }
    await waitForIdle(reopened)
    let match = try XCTUnwrap(reopened.match(try XCTUnwrap(reopened.remotes.first)))
    XCTAssertEqual(match.path, local.path)
    XCTAssertTrue(reopened.eligibleMissingStars.isEmpty)
    let result = try XCTUnwrap(reopened.upstreamRun?.results.first)
    XCTAssertEqual(result.status, .skipped)
    XCTAssertTrue(result.reason?.localizedCaseInsensitiveContains("local") == true)
    reopened.setLocalOnly(false, for: match)
    XCTAssertFalse(reopened.isLocalOnly(match))
    XCTAssertEqual(reopened.syncFailure(for: match), originalFailure)
    XCTAssertEqual(reopened.branchQueue([match]).retry.map(\.path), [local.path])

    let restored = library.store()
    restored.start()
    await waitForIdle(restored)
    let restoredProject = try XCTUnwrap(restored.locals.first)
    XCTAssertFalse(restored.isLocalOnly(restoredProject))
    XCTAssertEqual(restored.syncFailure(for: restoredProject), originalFailure)
  }
}
