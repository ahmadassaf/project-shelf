import SwiftUI

extension UpstreamStatus {
  var displayLabel: String {
    switch self {
    case .updated: return "Updated"
    case .current: return "Current"
    case .checked: return "Checked"
    case .skipped: return "Skipped"
    case .failed: return "Failed"
    }
  }

  var displayColor: Color {
    switch self {
    case .updated, .current, .checked: return .teal
    case .skipped: return .orange
    case .failed: return .red
    }
  }
}

extension UpstreamRun {
  fileprivate var displayTitle: String {
    if isRunning { return title }
    let activity: String
    switch title {
    case "Checking upstreams": activity = "Upstream check"
    case "Updating branches": activity = "Branch sync"
    case "Retrying branches": activity = "Branch retry"
    case "Syncing stars": activity = "Star sync"
    default: activity = "Repository sync"
    }
    if stopRequested { return activity + " stopped" }
    if issue != nil { return activity + " ended with an error" }
    if results.contains(where: { $0.status == .failed }) {
      return activity + " finished with errors"
    }
    return activity + " finished"
  }

  fileprivate var resultCounts: String {
    let ordered: [UpstreamStatus] = [.updated, .current, .checked, .skipped, .failed]
    let counts = Dictionary(grouping: results, by: \.status)
    var parts = ordered.compactMap { status -> String? in
      guard let count = counts[status]?.count else { return nil }
      return "\(count.formatted()) \(status.displayLabel.lowercased())"
    }
    if finderWarningCount > 0 {
      parts.append(CloneBatchReport.finderWarningCount(finderWarningCount))
    }
    return parts.joined(separator: " · ")
  }
}

struct UpstreamRunPanel: View {
  let run: UpstreamRun
  let onStop: () -> Void
  let onDetails: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        if !run.isRunning
          && (run.issue != nil || run.results.contains(where: { $0.status == .failed }))
        {
          Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
            .accessibilityHidden(true)
        }
        Text(run.displayTitle).font(.callout.weight(.semibold))
          .lineLimit(2).fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 3)
        if run.isRunning {
          Button(run.stopRequested ? "Stopping…" : "Stop", action: onStop)
            .disabled(run.stopRequested)
            .help("Finish the active repositories and stop before starting another")
        }
        Button(run.isRunning ? "View details…" : "View results…", action: onDetails)
      }
      .controlSize(.small)
      if run.isRunning {
        if let preparation = run.preparation {
          HStack(spacing: 7) {
            ProgressView().controlSize(.small)
            Text(preparation).font(.callout).foregroundStyle(.secondary)
          }
        } else {
          ProgressView(value: Double(run.completed), total: Double(max(1, run.total)))
            .progressViewStyle(.linear)
            .accessibilityLabel("Upstream progress")
            .accessibilityValue("\(run.completed) of \(run.total) finished")
        }
      }
      if run.total > 0 {
        let counts = run.resultCounts
        Text(
          "\(run.completed.formatted()) of \(run.total.formatted()) finished"
            + (counts.isEmpty ? "" : " · " + counts)
        )
        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      }
      if !run.active.isEmpty {
        VStack(alignment: .leading, spacing: 2) {
          ForEach(run.active) { project in
            Label(project.githubSlug ?? project.name, systemImage: "arrow.triangle.2.circlepath")
              .font(.callout).help(project.path)
              .accessibilityLabel("In progress: " + (project.githubSlug ?? project.name))
          }
        }
      }
      if let issue = run.issue {
        Label(issue, systemImage: "exclamationmark.circle")
          .font(.callout).foregroundStyle(.secondary)
          .lineLimit(2).help(issue)
      }
    }
    .padding(.horizontal, 10).padding(.vertical, 8)
    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
  }
}

struct UpstreamRunDetailsView: View {
  @ObservedObject var store: ShelfStore
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if let run = store.upstreamRun {
        Text(run.displayTitle).font(.title2.weight(.semibold))
        if !run.resultCounts.isEmpty {
          Text(run.resultCounts).font(.callout.monospacedDigit())
        }
        List {
          if let issue = run.issue {
            Label(issue, systemImage: "exclamationmark.circle").textSelection(.enabled)
          }
          if let preparation = run.preparation, run.isRunning {
            Text(preparation).foregroundStyle(.secondary)
          }
          if !run.active.isEmpty {
            Section("In progress") {
              ForEach(run.active) { project in
                VStack(alignment: .leading, spacing: 3) {
                  Text(project.githubSlug ?? project.name).fontWeight(.medium)
                  path(project.path)
                }.padding(.vertical, 3)
              }
            }
          }
          ForEach([UpstreamStatus.failed, .skipped, .updated, .current, .checked], id: \.self) {
            status in
            let rows = run.results.filter { $0.status == status }
            if !rows.isEmpty {
              Section("\(status.displayLabel) (\(rows.count))") {
                ForEach(rows) { result in
                  VStack(alignment: .leading, spacing: 4) {
                    Text(result.name).fontWeight(.semibold)
                    path(result.path)
                    if let reason = result.reason {
                      Text(reason).font(.callout).fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    }
                    if let warning = result.finderWarning {
                      Label(warning, systemImage: "exclamationmark.triangle")
                        .font(.callout).textSelection(.enabled)
                    }
                  }.padding(.vertical, 4)
                }
              }
            }
          }
          if !run.isRunning && run.results.isEmpty && run.issue == nil {
            Text(
              run.stopRequested
                ? "Stopped before any repositories started." : "No repositories to process."
            ).foregroundStyle(.secondary)
          }
        }
        .listStyle(.inset)
      }
      HStack {
        Spacer()
        Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
      }
    }
    .padding(20).frame(width: 550, height: 435)
  }

  private func path(_ path: String) -> some View {
    Text((path as NSString).abbreviatingWithTildeInPath)
      .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
  }
}
