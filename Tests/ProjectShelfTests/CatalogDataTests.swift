import Foundation
import XCTest

@testable import ProjectShelf

final class CatalogDataTests: XCTestCase {
  func testAnnotationsPersistByCheckoutAndClearingIsIntentional() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("state.json")
    var data = try CatalogData.read(at: url)
    let note = ProjectMetadata(
      tags: [" graph ", "Graph", "", "Work"], description: "  a local note  ")
    XCTAssertEqual(note, ProjectMetadata(tags: ["graph", "Work"], description: "a local note"))
    data.metadata["/Projects/tool"] = note
    data.metadata["/Projects/Archive/tool"] = ProjectMetadata(tags: [], description: "")
    try data.write(to: url)
    let read = try CatalogData.read(at: url)
    XCTAssertEqual(read.metadata, data.metadata)
    XCTAssertEqual(read.metadata.count, 2)
  }

  func testExplicitFinderApplyChangesOnlyTheSelectedFolder() throws {
    let library = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      .resolvingSymlinksInPath()
    let folder = library.appendingPathComponent("Example")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: library) }
    let row = try XCTUnwrap(LocalEngine.scan(root: library).first)
    let metadata = ProjectMetadata(tags: ["Research"], description: "")
    var catalog = CatalogData()
    catalog.metadata[row.metadataKey] = metadata
    try catalog.write(to: library.appendingPathComponent("notes.json"))
    XCTAssertEqual(try LocalEngine.inspect(row).finderTags, [])
    try FinderMetadata.apply(metadata, to: row)
    XCTAssertEqual(try LocalEngine.inspect(row).finderTags, ["Research"])

    let moved = library.appendingPathComponent("Moved")
    try FileManager.default.moveItem(at: folder, to: moved)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    XCTAssertThrowsError(try FinderMetadata.apply(metadata, to: row))
    let replacement = try LocalEngine.inspect(row)
    XCTAssertNotEqual(row.metadataKey, replacement.metadataKey)
    XCTAssertNil(catalog.metadata[replacement.metadataKey])
    XCTAssertTrue(replacement.finderTags.isEmpty)
  }

  func testFetchedTimestampBelongsToTheTrackedBranch() {
    var row = LocalProject(
      path: "/Projects/tool", name: "tool", collection: "Projects", isGit: true, isArchive: false)
    row.directoryIdentity = "volume-inode-birth"
    row.syncBranch = "main"
    row.upstream = "origin/main"
    let first = row.upstreamKey
    row.syncBranch = "feature"
    row.upstream = "origin/feature"
    XCTAssertNotEqual(first, row.upstreamKey)
  }

  func testSeparateSavesPreserveOtherCheckouts() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("Library.json")
    let first = try CatalogData.update(at: url) {
      $0.metadata["first"] = ProjectMetadata(tags: ["Work"], description: "")
    }
    _ = try CatalogData.update(at: url) { $0.fetched["branch"] = Date() }
    let last = try CatalogData.update(at: url) {
      $0.metadata["second"] = ProjectMetadata(tags: [], description: "notes")
    }
    XCTAssertEqual(last.metadata["first"], first.metadata["first"])
    XCTAssertNotNil(last.fetched["branch"])
    XCTAssertEqual(try CatalogData.read(at: url).metadata.count, 2)
  }

  func testMalformedStateIsReported() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    try Data("{".utf8).write(to: url)
    XCTAssertThrowsError(try CatalogData.read(at: url))
  }

  func testShellKeepsOutputAndHandlesFailureAndTimeout() throws {
    XCTAssertEqual(try Shell.run("/usr/bin/printf", [" %s\n", "two words"]), " two words\n")
    XCTAssertThrowsError(try Shell.run("/usr/bin/false", []))
    XCTAssertThrowsError(try Shell.run("/bin/sleep", ["2"], timeout: 0.05))
  }
}
