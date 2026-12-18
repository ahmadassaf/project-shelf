import Foundation

struct MissingStarsSelection {
  let repositories: [RemoteProject]
  var selectedIDs: Set<String>

  static func eligible(in catalog: [RemoteProject], hasLocal: (RemoteProject) -> Bool)
    -> [RemoteProject]
  {
    var seen = Set<String>()
    return catalog.filter { repo in
      repo.source == "Starred" && !repo.excluded && !repo.archived && !hasLocal(repo)
        && seen.insert(repo.id).inserted
    }
  }

  init(_ repositories: [RemoteProject]) {
    self.repositories = repositories
    selectedIDs = Set(repositories.map(\.id))
  }

  var selected: [RemoteProject] { repositories.filter { selectedIDs.contains($0.id) } }
}
