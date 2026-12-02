import AppKit
import SwiftUI

extension UsageReading {
    var remainingPercent: Double { 100 - usedPercent }
}

struct MetricState {
    var reading: UsageReading?
    var updatedAt: Date?
    var failed = false

    var percentage: String {
        reading.map { "\(Int($0.remainingPercent.rounded()))%" } ?? "—"
    }

    var isStale: Bool {
        reading != nil && (failed || Date().timeIntervalSince(updatedAt ?? .distantPast) > 120)
    }

    var color: NSColor {
        guard let reading, !isStale else { return .secondaryLabelColor }
        switch reading.usedPercent {
        case ..<50: return .systemGreen
        case ..<80: return .systemOrange
        default: return .systemRed
        }
    }
}

@MainActor
final class UsageStore: ObservableObject {
    @Published private(set) var metrics: [UsageMetric: MetricState] = [:]
    @Published private(set) var plans: [UsageProvider: String] = [:]
    @Published private(set) var completed: Set<UsageProvider> = []
    @Published private(set) var errors: [UsageProvider: String] = [:]
    @Published private(set) var lastAttempt: Date?
    @Published private var requests: [UUID: (provider: UsageProvider, task: Task<Void, Never>)] = [:]
    private var generation = 0
    private var polling: Task<Void, Never>?
    private let shellPath: Task<Result<String, ShellPathError>, Never>
    private var wakeObserver: NSObjectProtocol?

    var refreshing: Set<UsageProvider> { Set(requests.values.map(\.provider)) }

    init(shellPath: Task<Result<String, ShellPathError>, Never> = Task { await ShellPath.load() }) {
        self.shellPath = shellPath
        polling = Task { [weak self] in
            while !Task.isCancelled {
                self?.refresh()
                try? await Task.sleep(for: .seconds(60))
            }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func state(_ metric: UsageMetric) -> MetricState {
        metrics[metric] ?? MetricState()
    }

    func refresh() {
        generation += 1
        let generation = generation
        lastAttempt = Date()
        for provider in UsageProvider.allCases {
            let id = UUID()
            let task = Task { [weak self, shellPath] in
                let path = await shellPath.value
                guard !Task.isCancelled else {
                    self?.requests[id] = nil
                    return
                }
                let result: UsageFetchResult
                switch path {
                case .success(let path):
                    result = await UsageClient.fetch(provider, path: path)
                case .failure(let error):
                    result = UsageFetchResult(readings: [:], error: error.localizedDescription)
                }
                guard let self else { return }
                defer { self.requests[id] = nil }
                guard !Task.isCancelled, generation == self.generation else { return }
                let fetchedAt = Date()
                for metric in self.visibleMetrics(provider) where result.readings[metric] == nil {
                    if result.error == nil {
                        self.metrics[metric] = nil
                    } else {
                        self.metrics[metric]?.failed = true
                    }
                }
                for (metric, reading) in result.readings {
                    self.metrics[metric] = MetricState(reading: reading, updatedAt: fetchedAt)
                }
                if result.error == nil || result.plan != nil { self.plans[provider] = result.plan }
                self.completed.insert(provider)
                self.errors[provider] = result.error
            }
            requests[id] = (provider, task)
        }
    }

    func stop() {
        shellPath.cancel()
        polling?.cancel()
        generation += 1
        requests.values.forEach { $0.task.cancel() }
        requests.removeAll()
        UsageClient.cancelAll()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
    }

    func visibleMetrics(_ provider: UsageProvider) -> [UsageMetric] {
        metrics.keys.filter { $0.provider == provider }.sorted(by: UsageMetric.precedes)
    }

    func headline(_ provider: UsageProvider) -> UsageMetric? {
        let preferred: UsageMetric = provider == .claude ? .claudeSession : .codexWeekly
        let available = visibleMetrics(provider)
        let fresh = available.filter { !state($0).isStale }
        let candidates = fresh.isEmpty ? available : fresh
        return candidates.contains(preferred) ? preferred : candidates.first
    }

    var accessibilityLabel: String {
        UsageProvider.allCases.map { provider in
            guard let metric = headline(provider) else { return "\(provider.rawValue.capitalized): Unavailable" }
            let value = state(metric)
            return "\(metric.accessibilityName): \(value.percentage) remaining\(value.isStale ? ", stale" : "")"
        }.joined(separator: "; ")
    }
}
