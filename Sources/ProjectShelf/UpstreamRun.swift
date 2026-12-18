import Foundation

struct UpstreamFailure: Codable {
  let reason: String
  let requiresSync: Bool
}

struct BranchQueue {
  var ready: [LocalProject] = []
  var retry: [LocalProject] = []
  var skipped: [LocalProject] = []
}

enum UpstreamStatus: String {
  case updated, current, checked, skipped, failed
}

struct UpstreamResult: Identifiable {
  let id = UUID()
  let name: String
  let path: String
  let status: UpstreamStatus
  let reason: String?
  var finderWarning: String?

  init(name: String, path: String, status: UpstreamStatus, reason: String? = nil) {
    self.name = name
    self.path = path
    self.status = status
    self.reason = reason
  }

  init(_ project: LocalProject, _ status: UpstreamStatus, reason: String? = nil) {
    self.init(
      name: project.githubSlug ?? project.name, path: project.path, status: status, reason: reason)
  }
}

struct UpstreamRun {
  let title: String
  var preparation: String?
  var isRunning = true
  var stopRequested = false
  var total = 0
  var completed: Int { results.count }
  var active: [LocalProject] = []
  var results: [UpstreamResult] = []
  var finderWarningCount: Int { results.filter { $0.finderWarning != nil }.count }
  var issue: String?
}
