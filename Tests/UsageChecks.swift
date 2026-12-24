import Foundation
import AppKit

@main
struct UsageChecks {
    static func main() async {
        let claude = """
        Current session: 12% used · resets Sep 10 at 9:29pm (America/New_York)
        Current week (all models): 19% used · resets Sep 12 at 4:59am (America/New_York)
        Current week (Fable): 34% used · resets Sep 12 at 4:59am (America/New_York)
        """
        let parsedClaude = UsageClient.parseClaude(claude)
        assert(parsedClaude.error == nil)
        assert(parsedClaude.readings[.claudeSession]?.usedPercent == 12)
        assert(parsedClaude.readings[.claudeWeekly]?.usedPercent == 19)
        assert(parsedClaude.readings[.claudeModel("Fable")]?.usedPercent == 34)
        assert(parsedClaude.readings[.claudeSession]?.resetDescription == "Sep 10 at 9:29pm (America/New_York)")
        let weeklyClaude = UsageClient.parseClaude(claude.components(separatedBy: .newlines).dropFirst().joined(separator: "\n"))
        assert(weeklyClaude.error == nil && weeklyClaude.readings.count == 2 && weeklyClaude.readings[.claudeSession] == nil)
        let extraDetail = UsageClient.parseClaude("Current week (all models): 0% used · day 6 of 7 · resets Dec 26 at 1am (America/Los_Angeles)\nCurrent week (Fable): 1% used · day 6 of 7")
        assert(extraDetail.error == nil && extraDetail.readings[.claudeWeekly]?.usedPercent == 0)
        assert(extraDetail.readings[.claudeWeekly]?.resetDescription == "Dec 26 at 1am (America/Los_Angeles)")
        assert(extraDetail.readings[.claudeModel("Fable")]?.usedPercent == 1 && extraDetail.readings[.claudeModel("Fable")]?.resetDescription == nil)
        let partial = UsageClient.parseClaude("Current session: 0% used\nPer-model breakdown unavailable (rate limited)")
        assert(partial.readings[.claudeSession]?.usedPercent == 0)
        assert(partial.readings[.claudeModel("Fable")] == nil && partial.error != nil)
        assert(UsageClient.parseClaude("Current session: 101% used").readings.isEmpty)
        assert(UsageClient.parseClaude("Current session: -1% used").readings.isEmpty)
        assert(UsageClient.parseClaude(claude.replacingOccurrences(of: "(Fable)", with: "(Fable 5.1)")).readings[.claudeModel("Fable 5.1")]?.usedPercent == 34)

        setenv("TZ", "UTC", 1)
        NSTimeZone.resetSystemTimeZone()
        let codex = """
        2026-10-09T12:00:00Z WARN codex_core: a log line on stderr
        {"id":1,"result":{"userAgent":"codex","codexHome":"/tmp","platformFamily":"unix","platformOs":"macos"}}
        {"method":"account/rateLimits/updated","params":{}}
        {"id":2,"result":{"rateLimits":{"primary":{"usedPercent":12,"windowDurationMins":300,"resetsAt":1791990000},"secondary":{"usedPercent":63,"windowDurationMins":10080,"resetsAt":1792000000}}}}
        """
        let parsedCodex = UsageClient.parseCodex(codex)
        assert(parsedCodex?.error == nil)
        assert(parsedCodex?.readings[.codexWeekly]?.usedPercent == 63)
        assert(parsedCodex?.readings[.codexWeekly]?.resetDescription == "5:46 PM on 14 Oct")
        let sameDuration = UsageClient.parseCodex(codex.replacingOccurrences(of: "10080", with: "300"))
        assert(Set(sameDuration!.readings.keys.map(\.title)) == ["5-hour · Primary", "5-hour · Secondary"])
        let weeklyOnly = #"{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":62,"windowDurationMins":10080,"resetsAt":null},"secondary":null}}}"#
        assert(UsageClient.parseCodex(weeklyOnly)?.readings[.codexWeekly]?.usedPercent == 62)
        assert(UsageClient.parseCodex(weeklyOnly)?.readings[.codexWeekly]?.resetDescription == nil)
        assert(UsageClient.parseCodex(String(codex.dropLast())) == nil, "A partially written reply is not an answer yet")
        assert(UsageClient.parseCodex(codex.components(separatedBy: .newlines).dropLast().joined(separator: "\n")) == nil)
        let noWeekly = UsageClient.parseCodex(codex.replacingOccurrences(of: "10080", with: "1440"))
        assert(noWeekly?.readings.count == 2 && noWeekly?.error == nil)
        assert(UsageClient.parseCodex(codex.replacingOccurrences(of: ":63,", with: ":101,"))?.error != nil)
        assert(UsageClient.parseCodex(codex.replacingOccurrences(of: ":63,", with: ":100,"))?.readings[.codexWeekly]?.usedPercent == 100)
        let named = #"{"id":2,"result":{"rateLimits":{"planType":"pro","primary":null},"rateLimitsByLimitId":{"spark":{"limitName":"Spark","primary":{"usedPercent":17,"windowDurationMins":300}}}}}"#
        let spark = UsageClient.parseCodex(named)
        assert(spark?.plan == "pro" && spark?.readings.keys.first?.title == "Spark · 5-hour")
        let empty = UsageClient.parseCodex(#"{"id":2,"result":{"rateLimits":{"planType":"enterprise","primary":null,"secondary":null}}}"#)
        assert(empty != nil && empty?.error == nil && empty?.readings.isEmpty == true)
        let signedOut = UsageClient.parseCodex(#"{"id":2,"error":{"code":-32600,"message":"not signed in"}}"#)
        assert(signedOut?.readings.isEmpty == true && signedOut?.error?.contains("not signed in") == true)
        unsetenv("TZ")
        NSTimeZone.resetSystemTimeZone()

        let cleaned = TerminalText.clean("\u{1B}[32m" + claude + "\u{1B}[0m\u{1B}]0;private title\u{07}")
        assert(!cleaned.contains("\u{1B}") && !cleaned.contains("private title"))
        assert(UsageClient.parseClaude("\u{1B}[32m" + claude + "\u{1B}[0m").readings[.claudeModel("Fable")]?.usedPercent == 34)
        for (percent, expected) in [(49.0, NSColor.systemGreen), (49.5, .systemGreen), (50, .systemOrange), (79, .systemOrange), (79.5, .systemOrange), (80, .systemRed)] {
            assert(MetricState(reading: UsageReading(usedPercent: percent, resetDescription: nil), updatedAt: Date()).color == expected)
        }
        assert(MetricState(reading: UsageReading(usedPercent: 30, resetDescription: nil), updatedAt: Date()).percentage == "70%")
        assert(MetricState().color == .secondaryLabelColor)
        assert(MetricState(reading: UsageReading(usedPercent: 80, resetDescription: nil), updatedAt: .distantPast).color == .secondaryLabelColor)
        print("Usage parser checks passed.")

        if CommandLine.arguments.contains("--lifecycle") {
            await checkLifecycle()
            await checkShellPath()
        }

        if CommandLine.arguments.contains("--live") {
            let path: String
            switch await ShellPath.load() {
            case .success(let captured): path = captured
            case .failure(let error):
                print(error.localizedDescription)
                exit(1)
            }
            var failed = false
            for provider in UsageProvider.allCases {
                let result = await UsageClient.fetch(provider, path: path)
                for metric in result.readings.keys.sorted(by: UsageMetric.precedes) {
                    if let reading = result.readings[metric] {
                        print("\(metric.accessibilityName): \(reading.usedPercent)% used; resets \(reading.resetDescription ?? "unavailable")")
                    }
                }
                if let error = result.error {
                    print("\(provider.rawValue): \(error)")
                    failed = true
                }
            }
            UsageClient.cancelAll()
            if failed { exit(1) }
        }
    }

    static func checkLifecycle() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let originalPath = ProcessInfo.processInfo.environment["PATH"]
        defer {
            if let originalPath { setenv("PATH", originalPath, 1) } else { unsetenv("PATH") }
            unsetenv("AI_USAGE_TEST_PID_FILE")
            try? FileManager.default.removeItem(at: directory)
        }
        setenv("PATH", directory.path, 1)
        let missing = await UsageClient.fetch(.claude)
        assert(missing.readings.isEmpty && missing.error?.contains("PATH") == true)
        for provider in UsageProvider.allCases {
            let executable = directory.appendingPathComponent(provider.rawValue)
            let pidsFile = directory.appendingPathComponent("\(provider.rawValue).pids")
            setenv("AI_USAGE_TEST_PID_FILE", pidsFile.path, 1)
            try! #"""
            #!/bin/sh
            /bin/sleep 30 &
            child=$!
            printf '%s\n%s\n' "$$" "$child" > "$AI_USAGE_TEST_PID_FILE"
            wait "$child"
            """#.write(to: executable, atomically: true, encoding: .utf8)
            try! FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            let task = Task { await UsageClient.fetch(provider) }
            let started = Date()
            var pids: [pid_t] = []
            while Date().timeIntervalSince(started) < 3 {
                pids = ((try? String(contentsOf: pidsFile, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { pid_t($0) }
                if pids.count == 2 { break }
                try? await Task.sleep(for: .milliseconds(20))
            }
            assert(pids.count == 2, "Fake CLI must launch before cancellation")
            if provider == .claude { task.cancel() } else { UsageClient.cancelAll() }
            let result = await task.value
            assert(result.readings.isEmpty && result.error?.contains("cancelled") == true)
            for _ in 0..<100 {
                if pids.allSatisfy({ kill($0, 0) != 0 }) { break }
                try? await Task.sleep(for: .milliseconds(20))
            }
            assert(pids.allSatisfy { kill($0, 0) != 0 }, "Cancellation must stop CLI children")
        }
        let codex = directory.appendingPathComponent("codex")
        try! "#!/bin/sh\nprintf 'model: mock\\n'\nexit 1\n".write(to: codex, atomically: true, encoding: .utf8)
        try! FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: codex.path)
        let earlyExit = await UsageClient.fetch(.codex)
        assert(earlyExit.readings.isEmpty && earlyExit.error != nil)
        let claude = directory.appendingPathComponent("claude")
        try! "#!/bin/sh\n/bin/pwd > \"$0.cwd\"\nprintf 'Current session: 1%% used\\n'\n".write(to: claude, atomically: true, encoding: .utf8)
        _ = await UsageClient.fetch(.claude)
        let probeDirectory = try! String(contentsOf: directory.appendingPathComponent("claude.cwd"), encoding: .utf8)
        assert(probeDirectory.hasSuffix("/AI Usage\n"), "CLIs must not run in the shared temp folder")
        let probeFolder = FileManager.default.temporaryDirectory.appendingPathComponent("AI Usage")
        try! FileManager.default.removeItem(at: probeFolder)
        FileManager.default.createFile(atPath: probeFolder.path, contents: nil)
        let blocked = await UsageClient.fetch(.claude)
        try! FileManager.default.removeItem(at: probeFolder)
        assert(blocked.readings[.claudeSession]?.usedPercent == 1, "Probes must still run when the probe folder can't be created")
        try! #"""
        #!/bin/sh
        [ "$1" = app-server ] || exit 2
        while IFS= read -r line; do
            case $line in
                *account/rateLimits/read*) printf '%s\n' '{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":62,"windowDurationMins":10080,"resetsAt":null},"secondary":null}}}' ;;
            esac
        done
        """#.write(to: codex, atomically: true, encoding: .utf8)
        let served = await UsageClient.fetch(.codex)
        assert(served.error == nil && served.readings[.codexWeekly]?.usedPercent == 62, "Codex app server reply must become a reading")
        print("CLI PATH, cancellation, child cleanup, early-exit, working directory, and Codex app server checks passed.")
        await checkRefresh(in: directory)
    }

    @MainActor
    static func checkRefresh(in directory: URL) async {
        setenv("AI_USAGE_TEST_DIRECTORY", directory.path, 1)
        defer { unsetenv("AI_USAGE_TEST_DIRECTORY") }
        let claude = directory.appendingPathComponent("claude")
        try! #"""
        #!/bin/sh
        i=1
        while ! /bin/mkdir "$AI_USAGE_TEST_DIRECTORY/request-$i" 2>/dev/null; do
            i=$((i + 1))
        done
        printf '%s' "$$" > "$AI_USAGE_TEST_DIRECTORY/request-$i/pid"
        while [ ! -e "$AI_USAGE_TEST_DIRECTORY/release-$i" ]; do /bin/sleep 0.02; done
        printf 'Current session: %s%% used\nCurrent week (all models): 19%% used\nCurrent week (Fable): 34%% used\n' "$((i * 10))"
        """#.write(to: claude, atomically: true, encoding: .utf8)
        try! FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: claude.path)
        let store = UsageStore(shellPath: Task { .success(directory.path) })
        defer { store.stop() }

        // Startup and two immediate menu openings must all start a request.
        for request in 1...3 {
            if request > 1 { store.refresh() }
            await waitUntil {
                FileManager.default.fileExists(atPath: directory.appendingPathComponent("request-\(request)/pid").path)
            }
        }
        assert(store.refreshing.contains(.claude))
        try! Data().write(to: directory.appendingPathComponent("release-3"))
        await waitUntil { store.state(.claudeSession).reading?.usedPercent == 30 }
        for request in 1...2 {
            try! Data().write(to: directory.appendingPathComponent("release-\(request)"))
        }
        await waitUntil { store.refreshing.isEmpty }
        assert(store.state(.claudeSession).reading?.usedPercent == 30, "Older results must not overwrite the latest refresh")

        // Focusing Settings or any unrelated window must not refresh usage.
        let lastAttempt = store.lastAttempt
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: nil)
        try? await Task.sleep(for: .milliseconds(100))
        assert(store.lastAttempt == lastAttempt && store.refreshing.isEmpty, "Window focus must not trigger a refresh")

        // The newest successful snapshot defines which limits the account has.
        let weekly = directory.appendingPathComponent("weekly-output")
        let gate = directory.appendingPathComponent("original-claude")
        try! FileManager.default.copyItem(at: claude, to: gate)
        try! "#!/bin/sh\nprintf 'Current week (all models): 21%% used\\n'\n".write(to: weekly, atomically: true, encoding: .utf8)
        try! FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: weekly.path)
        try! FileManager.default.removeItem(at: claude)
        try! FileManager.default.copyItem(at: weekly, to: claude)
        store.refresh()
        await waitUntil { store.refreshing.isEmpty }
        assert(store.visibleMetrics(.claude) == [.claudeWeekly])
        assert(store.headline(.claude) == .claudeWeekly && store.errors[.claude] == nil)
        try! FileManager.default.removeItem(at: claude)
        store.refresh()
        await waitUntil { store.refreshing.isEmpty }
        assert(store.state(.claudeWeekly).isStale && store.headline(.claude) == .claudeWeekly)
        try! FileManager.default.moveItem(at: gate, to: claude)

        // Quitting must also cancel every overlapping request.
        var pids: [pid_t] = []
        for request in 4...5 {
            store.refresh()
            let file = directory.appendingPathComponent("request-\(request)/pid")
            await waitUntil { pid_t((try? String(contentsOf: file, encoding: .utf8)) ?? "") != nil }
            pids.append(pid_t(try! String(contentsOf: file, encoding: .utf8))!)
        }
        store.stop()
        await waitUntil { pids.allSatisfy { kill($0, 0) != 0 } }
        assert(store.refreshing.isEmpty)
        print("Explicit menu-open refresh, unrelated window focus, overlapping requests, latest-result ordering, and stop checks passed.")
    }

    @MainActor
    static func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<250 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
        assert(condition(), "Timed out waiting for the fake CLI")
    }
}
