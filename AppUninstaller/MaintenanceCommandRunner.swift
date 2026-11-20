import Foundation
import Darwin

struct MaintenanceCommandResult: Sendable {
    let success: Bool
    let output: String
    let timedOut: Bool
    let cancelled: Bool

    init(success: Bool, output: String, timedOut: Bool = false, cancelled: Bool = false) {
        self.success = success
        self.output = output
        self.timedOut = timedOut
        self.cancelled = cancelled
    }
}

private final class MaintenanceCommandState: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancellationRequested = false

    func register(_ process: Process) {
        lock.lock()
        self.process = process
        let shouldCancel = cancellationRequested
        lock.unlock()
        if shouldCancel, process.isRunning { process.terminate() }
    }

    func cancel() {
        lock.lock()
        cancellationRequested = true
        let process = process
        lock.unlock()
        if let process, process.isRunning { process.terminate() }
    }

    var isCancellationRequested: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancellationRequested
    }
}

private final class MaintenanceOutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func store(_ data: Data) {
        lock.lock()
        self.data = data
        lock.unlock()
    }

    func load() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

/// Owns the currently running child process so UI cancellation stops the real
/// work rather than only changing SwiftUI state.
final class MaintenanceCommandRunner: @unchecked Sendable {
    private let lock = NSLock()
    private var currentState: MaintenanceCommandState?

    func run(
        _ executable: String,
        _ arguments: [String],
        timeout: TimeInterval = 30
    ) async -> MaintenanceCommandResult {
        let state = MaintenanceCommandState()
        setCurrentState(state)

        let result = await withTaskCancellationHandler {
            await Task.detached(priority: .utility) {
                Self.runSynchronously(executable, arguments, timeout: timeout, state: state)
            }.value
        } onCancel: {
            state.cancel()
        }

        clearCurrentState(state)
        return result
    }

    func cancel() {
        lock.lock()
        let state = currentState
        lock.unlock()
        state?.cancel()
    }

    private func setCurrentState(_ state: MaintenanceCommandState) {
        lock.lock()
        currentState = state
        lock.unlock()
    }

    private func clearCurrentState(_ state: MaintenanceCommandState) {
        lock.lock()
        if currentState === state { currentState = nil }
        lock.unlock()
    }

    fileprivate static func runSynchronously(
        _ executable: String,
        _ arguments: [String],
        timeout: TimeInterval,
        state: MaintenanceCommandState? = nil
    ) -> MaintenanceCommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        do {
            try process.run()
            state?.register(process)

            let outputBuffer = MaintenanceOutputBuffer()
            let readGroup = DispatchGroup()
            readGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                outputBuffer.store(data)
                readGroup.leave()
            }

            let deadline = Date().addingTimeInterval(max(timeout, 0.05))
            var timedOut = false
            while process.isRunning {
                if state?.isCancellationRequested == true {
                    process.terminate()
                    break
                }
                if Date() >= deadline {
                    timedOut = true
                    process.terminate()
                    break
                }
                Thread.sleep(forTimeInterval: 0.02)
            }

            if process.isRunning {
                let graceDeadline = Date().addingTimeInterval(0.25)
                while process.isRunning && Date() < graceDeadline {
                    Thread.sleep(forTimeInterval: 0.01)
                }
                if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
            }
            process.waitUntilExit()
            readGroup.wait()
            let data = outputBuffer.load()

            let cancelled = state?.isCancellationRequested == true
            let output = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let diagnostic: String
            if timedOut {
                diagnostic = output.isEmpty ? "Command timed out." : output
            } else if cancelled {
                diagnostic = output.isEmpty ? "Command cancelled." : output
            } else {
                diagnostic = output
            }
            return MaintenanceCommandResult(
                success: !timedOut && !cancelled && process.terminationStatus == 0,
                output: diagnostic,
                timedOut: timedOut,
                cancelled: cancelled
            )
        } catch {
            return MaintenanceCommandResult(success: false, output: error.localizedDescription)
        }
    }
}

/// Synchronous compatibility wrapper for short, bounded commands and tests.
/// Interactive maintenance paths use MaintenanceCommandRunner.run instead.
func runCheckedMaintenanceCommand(_ executable: String, _ arguments: [String]) -> MaintenanceCommandResult {
    MaintenanceCommandRunner.runSynchronously(executable, arguments, timeout: 30)
}
