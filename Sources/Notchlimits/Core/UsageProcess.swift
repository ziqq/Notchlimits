import Darwin
import Foundation

/// A foreground CLI owned by a single usage request. Never log its output.
final class UsageProcess {
    enum Failure: Error { case timeout, closed, invalidOutput }

    static var allowsOptionalTelemetry: Bool {
        get { UserDefaults.standard.bool(forKey: "allowUsageCLITelemetry") }
        set { UserDefaults.standard.set(newValue, forKey: "allowUsageCLITelemetry") }
    }

    /// Apply only to the CLI children that fetch usage. Opting in leaves their own preferences in control.
    static func environment(for provider: Provider) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        guard !allowsOptionalTelemetry else { return environment }
        switch provider {
        case .kimi:
            environment["KIMI_DISABLE_TELEMETRY"] = "1"
        case .grok:
            for key in ["GROK_TELEMETRY_ENABLED", "GROK_TELEMETRY_TRACE_UPLOAD",
                        "GROK_TELEMETRY_MIXPANEL_ENABLED", "GROK_EXTERNAL_OTEL", "GROK_FEEDBACK_ENABLED"] {
                environment[key] = "0"
            }
        default:
            break
        }
        return environment
    }

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let diagnostics: Pipe?
    private let exited = DispatchSemaphore(value: 0)
    private let directory: URL
    private var pending = Data()

    init(binary: URL, arguments: [String], environment: [String: String], captureStandardError: Bool = false) throws {
        diagnostics = captureStandardError ? Pipe() : nil
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchlimits-usage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        process.executableURL = binary
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = directory
        process.standardInput = input
        process.standardOutput = output
        process.standardError = diagnostics ?? FileHandle.nullDevice
        process.terminationHandler = { [exited] _ in exited.signal() }
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        do {
            try process.run()
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    deinit {
        try? input.fileHandleForWriting.close()
        if process.isRunning {
            process.terminate()
            if exited.wait(timeout: .now() + 1) == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
        }
        try? FileManager.default.removeItem(at: directory)
    }

    func send(_ message: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(10)
        try input.fileHandleForWriting.write(contentsOf: data)
    }

    func line(until deadline: DispatchTime) throws -> Data {
        let fd = output.fileHandleForReading.fileDescriptor
        while DispatchTime.now() < deadline {
            if let newline = pending.firstIndex(of: 10) {
                let line = Data(pending[..<newline])
                pending.removeSubrange(...newline)
                return line
            }
            guard pending.count < 1_048_576 else { throw Failure.invalidOutput }
            var descriptors = [pollfd(fd: fd, events: Int16(POLLIN), revents: 0)]
            try Self.waitForOutput(&descriptors, until: deadline)
            let data = output.fileHandleForReading.availableData
            guard !data.isEmpty else { throw Failure.closed }
            pending.append(data)
        }
        throw Failure.timeout
    }

    /// Drain both streams of a one-shot command without mixing diagnostics into JSON.
    func completedOutput(until deadline: DispatchTime) throws -> (status: Int32, stdout: Data, stderr: Data) {
        try input.fileHandleForWriting.close()
        let streams = [output.fileHandleForReading] + (diagnostics.map { [$0.fileHandleForReading] } ?? [])
        var descriptors = streams.map { pollfd(fd: $0.fileDescriptor, events: Int16(POLLIN), revents: 0) }
        var data = streams.map { _ in Data() }
        while descriptors.contains(where: { $0.fd >= 0 }) {
            try Self.waitForOutput(&descriptors, until: deadline)
            for index in descriptors.indices where descriptors[index].revents != 0 {
                let chunk = streams[index].availableData
                if chunk.isEmpty {
                    descriptors[index].fd = -1
                } else {
                    data[index].append(chunk)
                    guard data[index].count <= 1_048_576 else { throw Failure.invalidOutput }
                }
            }
        }
        if process.isRunning, exited.wait(timeout: deadline) == .timedOut, process.isRunning {
            throw Failure.timeout
        }
        return (process.terminationStatus, data[0], data.count > 1 ? data[1] : Data())
    }

    private static func waitForOutput(_ descriptors: inout [pollfd], until deadline: DispatchTime) throws {
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline.uptimeNanoseconds else { throw Failure.timeout }
            let remaining = deadline.uptimeNanoseconds - now
            let result = descriptors.withUnsafeMutableBufferPointer {
                poll($0.baseAddress, nfds_t($0.count), Int32((remaining + 999_999) / 1_000_000))
            }
            if result > 0 { return }
            if result == 0 { throw Failure.timeout }
            if errno != EINTR { throw Failure.closed }
        }
    }
}
