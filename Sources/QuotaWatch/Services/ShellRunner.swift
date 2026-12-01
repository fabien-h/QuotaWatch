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
}
