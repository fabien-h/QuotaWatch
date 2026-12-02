import Foundation

enum ShellRunner {
    struct Output: Sendable {
        let stdout: String
        let stderr: String
        let exitCode: Int32
    }

    static func run(
        executable: String,
        arguments: [String],
        timeoutSeconds: TimeInterval = 5.0
    ) async -> Output {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()

                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                let finished = DispatchSemaphore(value: 0)
                process.terminationHandler = { _ in
                    finished.signal()
                }

                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: Output(stdout: "", stderr: error.localizedDescription, exitCode: -1))
                    return
                }

                let waitResult = finished.wait(timeout: .now() + timeoutSeconds)
                if waitResult == .timedOut {
                    process.terminate()
                    continuation.resume(returning: Output(stdout: "", stderr: "Timed out", exitCode: -2))
                    return
                }

                let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                let stdout = String(data: stdoutData, encoding: .utf8) ?? ""
                let stderr = String(data: stderrData, encoding: .utf8) ?? ""

                continuation.resume(returning: Output(stdout: stdout, stderr: stderr, exitCode: process.terminationStatus))
            }
        }
    }

    static func resolveExecutable(named name: String) async -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/.local/bin/\(name)",
            "\(home)/.volta/bin/\(name)",
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "\(home)/.npm-global/bin/\(name)",
            "\(home)/.bun/bin/\(name)"
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }

        let output = await run(
            executable: "/bin/zsh",
            arguments: ["-lc", "command -v \(name)"],
            timeoutSeconds: 4.0
        )
        let resolved = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if output.exitCode == 0, !resolved.isEmpty, FileManager.default.isExecutableFile(atPath: resolved) {
            return resolved
        }
        return nil
    }
}
