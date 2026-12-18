import XCTest

@testable import ProjectShelf

final class TagSuggestionsTests: XCTestCase {
  private func tags(
    _ name: String, language: String? = nil, topics: [String] = [], description: String = ""
  ) -> [String] {
    TagSuggestions.tags(
      for: RemoteProject(
        slug: "llm-devx/\(name)", description: description, language: language, topics: topics,
        source: "Starred", excluded: false, archived: false
      ))
  }

  func testCategoryAndOriginalTopicsInOrder() {
    XCTAssertEqual(
      tags("tools", language: "Python", topics: ["graphrag", "DevX", "devx"]),
      ["LLM/RAG", "graphrag", "DevX"])
    XCTAssertEqual(
      tags("plain", language: "Swift", topics: ["devx", "MacOS", "macos"]), ["DevX", "MacOS"])
    XCTAssertEqual(tags("storage-cli", language: "Rust"), ["Command Line"])
    XCTAssertEqual(tags("my_rag_cli"), ["LLM/RAG"])
  }

  func testUsesScriptsCategoryPrecedenceAndLanguageFallbacks() {
    XCTAssertEqual(tags("browser-extension", description: "Notebook for userscripts"), ["AI/ML/DS"])
    XCTAssertEqual(tags("browser-extension", description: "CLI plugin"), ["Browser Extensions"])
    XCTAssertEqual(tags("dotfiles", language: "Shell"), ["DevX"])
    XCTAssertEqual(
      tags("package", description: "SPARQL middleware"), ["Semantic Web/Knowledge Management"])
    XCTAssertEqual(tags("shared", language: "TypeScript"), ["Node.js Modules"])
    XCTAssertEqual(
      tags("shared", language: "TypeScript", description: "React dashboard"), ["Web Applications"])
    XCTAssertEqual(tags("shared", language: "Python"), ["AI/ML/DS"])
    XCTAssertEqual(tags("shared", language: "Ruby"), ["Web Applications"])
    XCTAssertEqual(tags("shared"), ["DevX"])
  }

  func testFinderTakesOneScriptCategoryAndNormalizesDescriptions() throws {
    let repo = try GitHub.details(for: "example/storage-cli") { executable, arguments, _ in
      XCTAssertEqual(executable, "gh")
      XCTAssertTrue(arguments.contains("repos/example/storage-cli"))
      return
        #"{"full_name":"example/storage-cli","description":"Helpful\ntool\t🔎","language":"Rust","topics":["cli","search"],"size":1,"archived":false,"fork":false}"#
    }
    XCTAssertEqual(
      TagSuggestions.finderDetails(for: repo),
      ProjectMetadata(tags: ["LLM/RAG"], description: "Helpful tool 🔎"))
    XCTAssertEqual(TagSuggestions.tags(for: repo), ["Command Line", "cli", "search"])
    XCTAssertThrowsError(
      try GitHub.details(for: "other/storage-cli") { _, _, _ in
        #"{"full_name":"example/storage-cli","size":1,"archived":false,"fork":false}"#
      })
    XCTAssertThrowsError(
      try GitHub.details(for: "../bad") { _, _, _ in
        XCTFail("Unexpected remote lookup")
        return ""
      })
  }
}
