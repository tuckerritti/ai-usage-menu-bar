import Foundation

enum UsageProvider: String, CaseIterable, Sendable {
    case claude, codex
}

struct UsageMetric: Hashable, Sendable {
    let provider: UsageProvider
    let title: String
    let bucket: String
    let order: Int

    init(_ provider: UsageProvider, _ title: String, bucket: String = "", order: Int) {
        self.provider = provider
        self.title = title
        self.bucket = bucket
        self.order = order
    }

    static let claudeSession = UsageMetric(.claude, "Session", order: 0)
    static let claudeWeekly = UsageMetric(.claude, "Weekly · all models", order: 1)
    static func claudeModel(_ model: String) -> Self { Self(.claude, "Weekly · \(model)", order: 2) }
    static let codexWeekly = UsageMetric(.codex, "Weekly", order: 10_080)

    var accessibilityName: String {
        "\(provider == .claude ? "Claude" : "Codex") \(title)"
    }

    static func precedes(_ lhs: Self, _ rhs: Self) -> Bool {
        (lhs.bucket, lhs.order, lhs.title) < (rhs.bucket, rhs.order, rhs.title)
    }
}

struct UsageReading: Sendable {
    let usedPercent: Double
    let resetDescription: String?
}

struct UsageFetchResult: Sendable {
    let readings: [UsageMetric: UsageReading]
    let error: String?
    var plan: String? = nil
}

enum UsageClient {
    private static let commands = ActiveCommands.shared

    static func fetch(_ provider: UsageProvider, path: String? = ProcessInfo.processInfo.environment["PATH"]) async -> UsageFetchResult {
        let command = CLICommand(provider: provider, path: path)
        commands.insert(command.managed)
        defer { commands.remove(command.managed) }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: command.run())
                }
            }
        } onCancel: {
            command.managed.cancel()
        }
    }

    static func cancelAll() { commands.cancelAll() }

    static func parseClaude(_ output: String) -> UsageFetchResult {
        let text = TerminalText.clean(output)
        let pattern = #"(?i)^(Current session|Current week(?: \(([^)]+)\))?):\s*(\d+(?:\.\d+)?)% used(?:\s*·(?!\s*resets\s)[^·]+)*(?:\s*·\s*resets\s+(.+))?\s*$"#
        var readings: [UsageMetric: UsageReading] = [:]
        var malformed = false
        for line in text.components(separatedBy: .newlines) {
            let line = line.trimmingCharacters(in: .whitespaces)
            guard line.lowercased().hasPrefix("current session:") || line.lowercased().hasPrefix("current week") else { continue }
            guard let match = captures(pattern, in: line), let percent = Double(match[2]), (0...100).contains(percent) else {
                malformed = true
                continue
            }
            let metric: UsageMetric
            if match[0].lowercased() == "current session" { metric = .claudeSession }
            else if match[1].isEmpty || match[1].lowercased() == "all models" { metric = .claudeWeekly }
            else { metric = .claudeModel(match[1]) }
            readings[metric] = UsageReading(usedPercent: percent, resetDescription: match[3].nilIfEmpty)
        }
        let error: String?
        if text.localizedCaseInsensitiveContains("rate limit") {
            error = "Claude usage is temporarily rate limited. Try again later."
        } else if malformed || readings.isEmpty {
            error = "Claude did not report readable usage for one or more limits. Check claude /usage in Terminal."
        } else {
            error = nil
        }
        return UsageFetchResult(readings: readings, error: error)
    }

    static let codexRequests = [
        #"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"ai-usage","version":"1"}}}"#,
        #"{"method":"initialized"}"#,
        #"{"id":2,"method":"account/rateLimits/read","params":{"excludeResetCreditDetails":true}}"#
    ].map { $0 + "\n" }.joined()

    /// Reads the `codex app-server` reply to request 2; nil until that reply arrives.
    static func parseCodex(_ output: String) -> UsageFetchResult? {
        let replies = output.split(whereSeparator: \.isNewline).compactMap {
            try? JSONDecoder().decode(CodexReply.self, from: Data($0.utf8))
        }
        guard let reply = replies.first(where: { $0.id == 2 }) else { return nil }
        if let error = reply.error {
            return UsageFetchResult(readings: [:], error: "Codex could not read usage: \(error.message)")
        }
        guard let result = reply.result else {
            return UsageFetchResult(readings: [:], error: "Codex returned an unreadable usage response.")
        }
        var buckets = result.rateLimitsByLimitId ?? [:]
        if let base = result.rateLimits {
            let id = base.limitId ?? "codex"
            if buckets[id] == nil { buckets[id] = base }
        }
        guard !buckets.isEmpty else {
            return UsageFetchResult(readings: [:], error: "Codex did not return usage information.")
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "h:mm a 'on' d MMM"
        var readings: [UsageMetric: UsageReading] = [:]
        var invalid = false
        for (id, limits) in buckets {
            let bucket = id == "codex" ? "" : id
            for (slot, window) in [("Primary", limits.primary), ("Secondary", limits.secondary)] {
                guard let window else { continue }
                guard (0...100).contains(window.usedPercent) else { invalid = true; continue }
                let duration = window.windowDurationMins
                let label: String
                switch duration {
                case 300: label = "5-hour"
                case 1440: label = "Daily"
                case 10_080: label = "Weekly"
                case let minutes? where minutes > 0: label = "\(minutes)-minute"
                default: label = slot
                }
                let sameDuration = duration != nil && limits.primary?.windowDurationMins == limits.secondary?.windowDurationMins
                let windowLabel = sameDuration ? "\(label) · \(slot)" : label
                let title = bucket.isEmpty ? windowLabel : "\(limits.limitName ?? id) · \(windowLabel)"
                let metric = UsageMetric(.codex, title, bucket: bucket, order: duration ?? (slot == "Primary" ? Int.max - 1 : Int.max))
                let reset = window.resetsAt.map { formatter.string(from: Date(timeIntervalSince1970: $0)) }
                readings[metric] = UsageReading(usedPercent: window.usedPercent, resetDescription: reset)
            }
        }
        return UsageFetchResult(readings: readings, error: invalid ? "Codex returned an invalid usage percentage." : nil,
                                plan: result.rateLimits?.planType ?? buckets.sorted { $0.key < $1.key }.compactMap { $0.value.planType }.first)
    }

    private static func captures(_ pattern: String, in text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1..<match.numberOfRanges).map { index in
            Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
        }
    }
}

private struct CodexReply: Decodable {
    struct Window: Decodable {
        let usedPercent: Double
        let windowDurationMins: Int?
        let resetsAt: Double?
    }
    struct Limits: Decodable {
        let planType: String?
        let limitName: String?
        let limitId: String?
        let primary: Window?
        let secondary: Window?
    }
    struct Result: Decodable {
        let rateLimits: Limits?
        let rateLimitsByLimitId: [String: Limits]?
    }
    struct Failure: Decodable { let message: String }
    let id: Int?
    let result: Result?
    let error: Failure?
}

private extension String {
    var nilIfEmpty: String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}

// Parsing the accumulated stream also handles UTF-8 and ANSI sequences split across reads.
enum TerminalText {
    static func clean(_ text: String) -> String {
        var result = text
        for pattern in ["\\x1B\\][^\\x07\\x1B]*(?:\\x07|\\x1B\\\\)", "\\x1B\\[[0-?]*[ -/]*[@-~]", "\\x1B[()][A-Z0-9]", "\\x1B[@-_]"] {
            result = result.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        return result.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }
}

final class ActiveCommands: @unchecked Sendable {
    static let shared = ActiveCommands()
    private let lock = NSLock()
    private var entries: [UUID: ManagedProcess] = [:]

    func insert(_ command: ManagedProcess) { lock.lock(); defer { lock.unlock() }; entries[command.id] = command }
    func remove(_ command: ManagedProcess) { lock.lock(); defer { lock.unlock() }; entries[command.id] = nil }
    func cancelAll() {
        lock.lock()
        let current = Array(entries.values)
        lock.unlock()
        current.forEach { $0.cancel() }
    }
}

final class ManagedProcess: @unchecked Sendable {
    let id = UUID()
    let process = Process()
    private let lock = NSLock()
    private var cancelled = false

    func launch() throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled else { return false }
        try process.run()
        return true
    }

    func cancel() {
        lock.lock()
        cancelled = true
        stopLocked()
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        stopLocked()
    }

    private func stopLocked() {
        if process.isRunning {
            let root = process.processIdentifier
            let children = Self.descendants(of: root)
            // Never signal an inherited/app process group.
            for child in children.reversed() where child > 1 {
                if getpgid(child) == child, child != getpgrp() { kill(-child, SIGKILL) }
                kill(child, SIGKILL)
            }
            kill(root, SIGKILL)
        }
    }

    private static func descendants(of parent: pid_t) -> [pid_t] {
        // ponytail: probes normally have few children; size dynamically if shell startup exceeds 256.
        var pids = [pid_t](repeating: 0, count: 256)
        let count = pids.withUnsafeMutableBytes { proc_listchildpids(parent, $0.baseAddress, Int32($0.count)) }
        guard count > 0 else { return [] }
        let children = Array(pids.prefix(Int(count))).filter { $0 > 1 }
        return children + children.flatMap { descendants(of: $0) }
    }
}

private final class CLICommand: @unchecked Sendable {
    let managed = ManagedProcess()
    private let provider: UsageProvider
    private let path: String?
    private var process: Process { managed.process }

    init(provider: UsageProvider, path: String?) {
        self.provider = provider
        self.path = path
    }

    func run() -> UsageFetchResult {
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = path
        // The CLIs index their working directory, and the shared temp folder holds thousands of files.
        var workingDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("AI Usage", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
        } catch {
            workingDirectory = FileManager.default.temporaryDirectory
        }
        guard let executable = Self.resolve(provider.rawValue, path: environment["PATH"], relativeTo: workingDirectory) else {
            return failure("\(provider.rawValue) was not found on your shell's PATH. Update your shell configuration and relaunch AI Usage.")
        }
        let input = Pipe()
        let output = Pipe()
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        process.currentDirectoryURL = workingDirectory
        if provider == .claude {
            environment["CLAUDE_CODE_SKIP_PROMPT_HISTORY"] = "1"
            environment["DISABLE_AUTOUPDATER"] = "1"
            process.executableURL = executable
            process.arguments = ["--safe-mode", "--permission-mode", "plan", "--tools", "", "--no-session-persistence", "--print", "/usage"]
        } else {
            // The app server answers rate limits without starting a session, MCP servers, or a terminal UI.
            // Plugins would make it fetch marketplaces from GitHub on every start.
            process.executableURL = executable
            process.arguments = ["app-server", "--disable", "plugins"]
        }
        process.environment = environment
        do {
            guard try managed.launch() else { return failure("Refresh cancelled.") }
        } catch { return failure("Could not launch \(provider.rawValue): \(error.localizedDescription)") }
        defer {
            managed.stop()
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
        }
        try? output.fileHandleForWriting.close()
        try? input.fileHandleForReading.close()
        if provider == .codex { send(UsageClient.codexRequests, to: input) }
        let fd = output.fileHandleForReading.fileDescriptor
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        let started = Date()
        while Date().timeIntervalSince(started) < 20 {
            if managed.isCancelled { return failure("Refresh cancelled.") }
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                data.append(contentsOf: buffer.prefix(count))
                if data.count > 1_048_576 { return failure("\(provider.rawValue) returned too much output.") }
                if provider == .codex, let result = UsageClient.parseCodex(String(decoding: data, as: UTF8.self)) { return result }
            }
            if !process.isRunning, count <= 0 {
                let text = String(decoding: data, as: UTF8.self)
                let parsed = provider == .claude ? UsageClient.parseClaude(text) : UsageClient.parseCodex(text) ?? failure("Codex did not answer its usage request.")
                if process.terminationStatus == 0 { return parsed }
                return UsageFetchResult(readings: parsed.readings, error: "\(provider.rawValue) exited with status \(process.terminationStatus). Run its usage command in Terminal to check sign-in and CLI compatibility.")
            }
            if count <= 0 { usleep(20_000) }
        }
        let partial = provider == .claude ? UsageClient.parseClaude(String(decoding: data, as: UTF8.self)).readings : [:]
        return UsageFetchResult(readings: partial, error: "\(provider.rawValue) usage timed out. Run its usage command in Terminal to check sign-in or startup prompts.")
    }

    private func send(_ text: String, to pipe: Pipe) {
        try? pipe.fileHandleForWriting.write(contentsOf: Data(text.utf8))
    }

    private func failure(_ message: String) -> UsageFetchResult { UsageFetchResult(readings: [:], error: message) }

    private static func resolve(_ name: String, path: String?, relativeTo directory: URL) -> URL? {
        guard let path else { return nil }
        for component in path.components(separatedBy: ":") {
            let folder = component.isEmpty ? directory : URL(fileURLWithPath: component, relativeTo: directory)
            let url = folder.appendingPathComponent(name).standardizedFileURL
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue,
               FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }
}
