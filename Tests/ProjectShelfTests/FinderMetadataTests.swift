import Darwin
import Foundation
import XCTest

@testable import ProjectShelf

final class FinderMetadataTests: XCTestCase {
  private var root: URL!
  private var folder: URL!
  private var project: LocalProject!
  private let details = ProjectMetadata(
    tags: ["LLM/RAG", "topic"], description: "A GitHub description.")

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      .resolvingSymlinksInPath()
    folder = root.appendingPathComponent("fixture")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    _ = try git(["init", "-b", "main"])
    _ = try git(["remote", "add", "origin", "git@github.com:example/fixture.git"])
    project = try XCTUnwrap(LocalEngine.scan(root: root).first)
  }

  override func tearDownWithError() throws {
    if let root { try FileManager.default.removeItem(at: root) }
  }

  @discardableResult
  private func git(_ args: [String]) throws -> String {
    try Shell.run("git", ["-C", folder.path] + args)
  }

  private func put(_ value: Any, key: String, at url: URL) throws {
    let data = try PropertyListSerialization.data(
      fromPropertyList: value, format: .binary, options: 0)
    XCTAssertEqual(
      data.withUnsafeBytes {
        setxattr(url.path, key, $0.baseAddress, data.count, 0, XATTR_NOFOLLOW)
      }, 0)
  }

  private func rawTags() throws -> [String] {
    let key = "com.apple.metadata:_kMDItemUserTags"
    let size = getxattr(folder.path, key, nil, 0, 0, XATTR_NOFOLLOW)
    if size == -1 && errno == ENOATTR { return [] }
    var data = Data(count: max(0, size))
    XCTAssertEqual(
      data.withUnsafeMutableBytes {
        getxattr(folder.path, key, $0.baseAddress, size, 0, XATTR_NOFOLLOW)
      }, size)
    return try XCTUnwrap(
      PropertyListSerialization.propertyList(from: data, format: nil) as? [String])
  }

  func testFillsOneColoredCategoryAndPreservesExistingCommentsAndTags() throws {
    let updated = try FinderMetadata.fillMissing(details, for: project) { target, proposal in
      XCTAssertEqual(try LocalEngine.directoryIdentity(at: target), self.project.directoryIdentity)
      try self.put(proposal, key: "com.apple.metadata:kMDItemFinderComment", at: target)
      return proposal
    }
    XCTAssertEqual(updated.finderTags, ["LLM/RAG"])
    XCTAssertEqual(updated.finderDescription, details.description)
    XCTAssertEqual(try rawTags(), ["LLM/RAG\n2"])
    XCTAssertEqual(try folder.resourceValues(forKeys: [.labelNumberKey]).labelNumber, 2)
    try put(["My tag\n3", "Other\n6"], key: "com.apple.metadata:_kMDItemUserTags", at: folder)
    try put("My description", key: "com.apple.metadata:kMDItemFinderComment", at: folder)
    let preserved = try FinderMetadata.fillMissing(details, for: project) { _, _ in
      XCTFail("Existing comments should not trigger Automation.")
      return ""
    }
    XCTAssertEqual(preserved.finderDescription, "My description")
    XCTAssertEqual(try rawTags(), ["My tag\n3", "Other\n6"])
  }

  func testPreservesLiveCommentMissingFromMetadataCache() throws {
    let updated = try FinderMetadata.fillMissing(details, for: project) { _, _ in
      "User's live Finder comment"
    }
    XCTAssertEqual(updated.finderDescription, "User's live Finder comment")
    XCTAssertEqual(try rawTags(), ["LLM/RAG\n2"])
  }

  func testCommentDenialLeavesTagAndATagErrorDoesNotBlockComment() throws {
    XCTAssertThrowsError(
      try FinderMetadata.fillMissing(details, for: project) { _, _ in
        throw ShelfError("Not authorized to send Apple events.")
      }
    ) { error in XCTAssertTrue(error.localizedDescription.contains("Not authorized")) }
    XCTAssertEqual(try rawTags(), ["LLM/RAG\n2"])
    try put("invalid existing tag value", key: "com.apple.metadata:_kMDItemUserTags", at: folder)
    var wroteComment = false
    XCTAssertThrowsError(
      try FinderMetadata.fillMissing(details, for: project) { target, proposal in
        try self.put(proposal, key: "com.apple.metadata:kMDItemFinderComment", at: target)
        wroteComment = true
        return proposal
      }
    ) { error in XCTAssertTrue(error.localizedDescription.contains("Finder tag")) }
    XCTAssertTrue(wroteComment)
    XCTAssertEqual(try LocalEngine.inspect(project).finderDescription, details.description)
  }

  func testRefusesDifferentSlugChangedRemoteOrGitMarker() throws {
    func rejects(_ row: LocalProject) throws {
      XCTAssertThrowsError(
        try FinderMetadata.fillMissing(details, for: row) { _, _ in
          XCTFail("Mismatched repository reached Finder.")
          return ""
        })
      XCTAssertEqual(try rawTags(), [])
    }
    var alias = project!
    alias.githubSlug = "another/fixture"
    try rejects(alias)
    try git(["remote", "set-url", "origin", "git@github.com:another/fixture.git"])
    try rejects(project)
    try git(["remote", "set-url", "origin", "git@github.com:example/fixture.git"])
    let marker = folder.appendingPathComponent(".git")
    try FileManager.default.moveItem(at: marker, to: root.appendingPathComponent("old-git"))
    try git(["init", "-b", "main"])
    try git(["remote", "add", "origin", "git@github.com:example/fixture.git"])
    try rejects(project)
  }

  func testFolderReplacementDuringFinderRequestCannotReceiveComment() throws {
    let original = root.appendingPathComponent("moved")
    XCTAssertThrowsError(
      try FinderMetadata.fillMissing(details, for: project) { pinned, proposed in
        try FileManager.default.moveItem(at: self.folder, to: original)
        try FileManager.default.createDirectory(at: self.folder, withIntermediateDirectories: false)
        try self.put(proposed, key: "com.apple.metadata:kMDItemFinderComment", at: pinned)
        return proposed
      })
    var moved = project!
    moved.path = original.path
    XCTAssertEqual(try LocalEngine.inspect(moved).finderDescription, details.description)
    XCTAssertEqual(try LocalEngine.inspect(project).finderDescription, "")
    XCTAssertEqual(try rawTags(), [])
  }

  func testRefusesSymlinkAndReplacementDirectory() throws {
    let old = root.appendingPathComponent("original")
    try FileManager.default.moveItem(at: folder, to: old)
    try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: old)
    XCTAssertThrowsError(
      try FinderMetadata.fillMissing(details, for: project) { _, _ in
        XCTFail()
        return ""
      })
    try FileManager.default.removeItem(at: folder)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    try FileManager.default.moveItem(
      at: old.appendingPathComponent(".git"), to: folder.appendingPathComponent(".git"))
    XCTAssertThrowsError(
      try FinderMetadata.fillMissing(details, for: project) { _, _ in
        XCTFail()
        return ""
      })
    XCTAssertEqual(try rawTags(), [])
  }
}
