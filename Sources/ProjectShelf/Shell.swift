import Darwin
import Foundation

struct ShelfError: LocalizedError {
  let detail: String
  init(_ detail: String) { self.detail = detail }
  var errorDescription: String? { detail }
}

enum Shell {
  /// Capture on disk so either stream can exceed the pipe buffer without deadlocking Git.
  static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval = 30) throws
    -> String
  {
    let fm = FileManager.default
    let search = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
    let candidates = executable.hasPrefix("/") ? [executable] : search.map { $0 + "/" + executable }
    guard let binary = candidates.first(where: fm.isExecutableFile(atPath:)) else {
      throw ShelfError("Install \(executable) and try again.")
    }
    let folder = fm.temporaryDirectory.appendingPathComponent("ProjectShelf-" + UUID().uuidString)
    try fm.createDirectory(
      at: folder, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: folder) }
    let out = folder.appendingPathComponent("out")
    let err = folder.appendingPathComponent("err")
    guard fm.createFile(atPath: out.path, contents: nil),
      fm.createFile(atPath: err.path, contents: nil)
    else {
      throw ShelfError("Could not create the command output files.")
    }
    let stdout = try FileHandle(forWritingTo: out)
    let stderr = try FileHandle(forWritingTo: err)
    defer {
      try? stdout.close()
      try? stderr.close()
    }
    let process = Process()
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = (search + [env["PATH"] ?? ""]).joined(separator: ":")
    env["GIT_TERMINAL_PROMPT"] = "0"
    env["GIT_OPTIONAL_LOCKS"] = "0"
    env["GIT_SSH_COMMAND"] = "/usr/bin/ssh -oBatchMode=yes -oConnectTimeout=10"
    env["GH_PROMPT_DISABLED"] = "1"
    env["GH_NO_UPDATE_NOTIFIER"] = "1"
    env["GH_PAGER"] = "cat"
    env["GIT_CONFIG_COUNT"] = "3"
    env["GIT_CONFIG_KEY_0"] = "core.hooksPath"
    env["GIT_CONFIG_VALUE_0"] = "/dev/null"
    env["GIT_CONFIG_KEY_1"] = "core.fsmonitor"
    env["GIT_CONFIG_VALUE_1"] = "false"
    env["GIT_CONFIG_KEY_2"] = "gc.auto"
    env["GIT_CONFIG_VALUE_2"] = "0"
    process.executableURL = URL(fileURLWithPath: binary)
    process.arguments = arguments
    process.environment = env
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = stdout
    process.standardError = stderr
    let finished = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in finished.signal() }
    try process.run()
    if finished.wait(timeout: .now() + timeout) == .timedOut {
      if process.isRunning { process.terminate() }
      if finished.wait(timeout: .now() + 2) == .timedOut, process.isRunning {
        kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()
      }
      throw ShelfError("\(executable) timed out. Check your connection and try again.")
    }
    guard process.terminationStatus == 0 else {
      let message = (try? String(contentsOf: err, encoding: .utf8)) ?? ""
      let clean = message.trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(
          of: #"(?i)(https?://)[^/\s@]+@"#, with: "$1", options: .regularExpression
        )
        .replacingOccurrences(
          of: #"(github_pat_|gh[pousr]_)[A-Za-z0-9_]+"#, with: "•••", options: .regularExpression)
      throw ShelfError(
        clean.isEmpty
          ? "\(executable) exited with status \(process.terminationStatus)."
          : String(clean.prefix(1600)))
    }
    return String(decoding: try Data(contentsOf: out), as: UTF8.self)
  }
}

/// Runs blocking work (Git subprocesses, Finder metadata) on a dedicated concurrent queue.
/// Swift's shared concurrency pool has one thread per core; blocking it with several slow
/// network operations starves every other task in the app. GCD adds threads to this queue
/// when its work blocks.
enum Blocking {
  private static let queue = DispatchQueue(
    label: "ProjectShelf.blocking", qos: .userInitiated, attributes: .concurrent)

  static func run<T>(_ work: @escaping () -> T) async -> T {
    await withCheckedContinuation { continuation in
      queue.async { continuation.resume(returning: work()) }
    }
  }
}
