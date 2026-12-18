import Foundation

/// Only GitHub-provided details cross into Finder automatically. Edited app notes stay private.
struct FinderSync {
  let catalog: [String: RemoteProject]
  let localOnly: Set<String>
  let lookup: (String) throws -> RemoteProject
  let write: (ProjectMetadata, LocalProject) throws -> LocalProject

  func canFill(_ project: LocalProject) -> Bool {
    guard project.isGit, !project.isArchive, !project.isLinkedCheckout,
      project.directoryIdentity != nil, project.gitMarkerIdentity != nil,
      !localOnly.contains(project.checkoutKey), let slug = project.githubSlug
    else { return false }
    let remote = catalog[slug.lowercased()]
    guard remote?.archived != true, remote?.excluded != true else { return false }
    return project.finderTags.isEmpty
      || (project.finderDescription.isEmpty && remote?.description.isEmpty != true)
  }

  enum Source {
    case catalog, catalogOrGitHub, github
  }

  func fill(_ project: LocalProject, source: Source = .catalogOrGitHub) -> (
    row: LocalProject, warning: String?
  ) {
    guard canFill(project), let slug = project.githubSlug else { return (project, nil) }
    do {
      let known = catalog[slug.lowercased()]
      guard known != nil || source != .catalog else { return (project, nil) }
      let repo = try source == .github ? lookup(slug) : (known ?? lookup(slug))
      guard repo.id == slug.lowercased(), !repo.archived, !repo.excluded else {
        return (project, nil)
      }
      let details = TagSuggestions.finderDetails(for: repo)
      guard project.finderTags.isEmpty || !details.description.isEmpty else {
        return (project, nil)
      }
      return (try write(details, project), nil)
    } catch {
      // Either field may have succeeded. Read it back without treating a Git success as a failure.
      let row = (try? LocalEngine.inspect(project)) ?? project
      return (row, "Finder details for \(slug) · \(error.localizedDescription)")
    }
  }
}
