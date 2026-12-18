import SwiftUI

struct CloneBatchProgress {
  let selectedIDs: Set<String>
  var total: Int { selectedIDs.count }
  var completed = 0
  var activeSlug: String?
  var updatingExisting = false
  var failures: [String: String] = [:]
  var finderWarnings: [String] = []
  var isReconciling = false
  var stopRequested = false
}

struct CloneBatchReport: Identifiable {
  let id = UUID()
  let root: URL
  let total: Int
  var cloned: [String] = []
  var updated: [String] = []
  var failures: [String] = []
  var failureReasons: [String: String] = [:]
  var finderWarnings: [String] = []
  var unstarted: [String] = []
  var issue: String?

  var summary: String {
    var parts = ["Cloned \(cloned.count) of \(total)"]
    if !updated.isEmpty { parts.append("\(updated.count) existing synced") }
    if !failures.isEmpty { parts.append("\(failures.count) failed") }
    if !unstarted.isEmpty { parts.append("\(unstarted.count) not started") }
    if !finderWarnings.isEmpty { parts.append(Self.finderWarningCount(finderWarnings.count)) }
    return parts.joined(separator: " · ")
  }

  static func finderWarningCount(_ count: Int) -> String {
    count == 1 ? "1 Finder warning" : "\(count.formatted()) Finder warnings"
  }
}

struct CloneBatchReportView: View {
  let report: CloneBatchReport
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Clone results").font(.title2.weight(.semibold))
      Text(report.summary).font(.headline)
      Text((report.root.path as NSString).abbreviatingWithTildeInPath)
        .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
      Divider()
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          if let issue = report.issue { Text(issue).textSelection(.enabled) }
          group("Failed", items: report.failures)
          group("Finder warnings", items: report.finderWarnings)
          group("Not started", items: report.unstarted)
          group("Cloned", items: report.cloned)
          group("Synced existing checkouts", items: report.updated)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 6)
      }
      HStack {
        Spacer()
        Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
      }
    }
    .padding(22).frame(width: 490, height: 390)
  }

  @ViewBuilder private func group(_ title: String, items: [String]) -> some View {
    if !items.isEmpty {
      VStack(alignment: .leading, spacing: 6) {
        Text(title).font(.headline)
        ForEach(items, id: \.self) { item in Text(item).font(.callout).textSelection(.enabled) }
      }
    }
  }
}
