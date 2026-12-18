import SwiftUI

struct CloneBatchProgressView: View {
  let progress: CloneBatchProgress
  let onStop: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 8) {
        Text(title).font(.callout.weight(.semibold))
        Spacer(minLength: 4)
        Text("\(progress.completed.formatted()) of \(progress.total.formatted()) finished")
          .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        if !progress.isReconciling {
          Button("Stop", action: onStop)
            .controlSize(.small)
            .disabled(progress.stopRequested)
            .help("Finish the current clone and stop before the next repository")
        }
      }
      ProgressView(value: Double(progress.completed), total: Double(max(1, progress.total)))
        .progressViewStyle(.linear)
        .accessibilityLabel("Clone progress")
        .accessibilityValue("\(progress.completed) of \(progress.total) repositories finished")
      HStack(spacing: 6) {
        if let slug = progress.activeSlug, !progress.isReconciling {
          Image(systemName: "arrow.down.to.line").accessibilityHidden(true)
          Text(slug).lineLimit(1).truncationMode(.middle).help(slug)
        } else {
          Text(detail)
        }
        if !progress.failures.isEmpty {
          Spacer(minLength: 4)
          Label(
            "\(progress.failures.count.formatted()) failed", systemImage: "exclamationmark.circle"
          )
          .fixedSize()
        }
      }
      .font(.caption).foregroundStyle(.secondary)
    }
    .padding(.horizontal, 10).padding(.vertical, 8)
    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
  }

  private var title: String {
    if progress.isReconciling { return "Refreshing local inventory" }
    if progress.stopRequested { return "Stopping clone batch" }
    if progress.updatingExisting { return "Syncing existing checkout" }
    return "Cloning repositories"
  }

  private var detail: String {
    if progress.isReconciling { return "Checking local copies against your stars…" }
    if progress.stopRequested { return "Finishing the batch…" }
    return progress.completed == 0 ? "Checking local copies…" : "Preparing the next repository…"
  }
}
