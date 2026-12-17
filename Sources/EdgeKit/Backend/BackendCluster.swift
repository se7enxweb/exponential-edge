// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Raised when no node of a backend could answer.
public struct BackendUnavailableError: Error, CustomStringConvertible, Sendable {
    public let site: String
    public let attempts: Int
    public let lastError: String
    public var description: String { "backend of `\(site)` unavailable after \(attempts) attempt(s): \(lastError)" }
}

/// Raised when a backend request takes longer than `timeoutSeconds`.
public struct BackendTimeoutError: Error, CustomStringConvertible, Sendable {
    public let seconds: Double
    public var description: String { "no answer within \(seconds) s" }
}

/// How a failed attempt is treated: `retry` tries the next node (and counts against this one), `final` is the answer
/// (the node itself is fine, as for a 404).
public enum FailureKind: Sendable {
    case retry
    case final
}

/// A snapshot of one node, for metrics and the readiness route.
public struct NodeStatus: Sendable, Codable, Equatable {
    public let url: String
    public let weight: Int
    public let healthy: Bool
    public let latencyMs: Double?
    public let consecutiveFailures: Int
}

/// The nodes of one site's backend: their health (active probes and passive request outcomes), the order a request
/// tries them in (by strategy), and failover from one to the next. No session affinity: any node may answer any
/// request, which the kernel's shared database and cluster file handler make safe.
public final class BackendCluster: @unchecked Sendable {
    struct Node {
        let config: BackendNodeConfig
        var healthy = true
        var consecutiveFailures = 0
        var consecutiveSuccesses = 0
        var latencyMs: Double?
    }

    public let siteID: String
    public let config: BackendConfig
    private let lock = NSLock()
    private var nodes: [Node]
    private var cursor = 0

    public init(siteID: String, config: BackendConfig, previous: BackendCluster? = nil) {
        self.siteID = siteID
        self.config = config
        let old = previous?.snapshotNodes() ?? []
        nodes = config.nodes.map { node in
            // A reload keeps what is known about a node that stays.
            if var kept = old.first(where: { $0.config.base == node.base }) {
                kept = Node(config: node, healthy: kept.healthy, consecutiveFailures: kept.consecutiveFailures, consecutiveSuccesses: kept.consecutiveSuccesses, latencyMs: kept.latencyMs)
                return kept
            }
            return Node(config: node)
        }
    }

    private func snapshotNodes() -> [Node] {
        lock.lock(); defer { lock.unlock() }
        return nodes
    }

    public var status: [NodeStatus] {
        snapshotNodes().map { NodeStatus(url: $0.config.base, weight: $0.config.weight, healthy: $0.healthy, latencyMs: $0.latencyMs, consecutiveFailures: $0.consecutiveFailures) }
    }

    public var hasHealthyNode: Bool {
        snapshotNodes().contains { $0.healthy && $0.config.weight > 0 }
    }

    /// The node URLs in the order one request tries them: healthy nodes by strategy, then the unhealthy ones as a last
    /// resort (a cluster that is all down still gets asked, so it is noticed as soon as it is back).
    public func plan(random: () -> Double = { Double.random(in: 0 ..< 1) }) -> [String] {
        lock.lock(); defer { lock.unlock() }
        let usable = nodes.indices.filter { nodes[$0].config.weight > 0 }
        let healthy = usable.filter { nodes[$0].healthy }
        let unhealthy = usable.filter { !nodes[$0].healthy }
        var order: [Int]
        switch config.strategy {
        case .weighted:
            order = []
            var pool = healthy
            while !pool.isEmpty {
                let total = pool.reduce(0) { $0 + nodes[$1].config.weight }
                var pick = random() * Double(total)
                var chosen = pool.count - 1
                for (position, index) in pool.enumerated() {
                    pick -= Double(nodes[index].config.weight)
                    if pick < 0 { chosen = position; break }
                }
                order.append(pool.remove(at: chosen))
            }
        case .leastLatency:
            // An unmeasured node goes first, so it gets measured.
            order = healthy.sorted { (nodes[$0].latencyMs ?? -1) < (nodes[$1].latencyMs ?? -1) }
        case .roundRobin:
            order = healthy
            if !order.isEmpty {
                let shift = cursor % order.count
                order = Array(order[shift...] + order[..<shift])
                cursor &+= 1
            }
        }
        return (order + unhealthy).map { nodes[$0].config.base }
    }

    /// Records an outcome: a success heals the node (passive), `unhealthyThreshold` failures in a row take it out.
    public func record(node url: String, success: Bool, latencyMs: Double?) {
        lock.lock(); defer { lock.unlock() }
        guard let index = nodes.firstIndex(where: { $0.config.base == url }) else { return }
        if let latencyMs {
            let previous = nodes[index].latencyMs ?? latencyMs
            nodes[index].latencyMs = previous * 0.7 + latencyMs * 0.3
        }
        if success {
            nodes[index].consecutiveFailures = 0
            nodes[index].consecutiveSuccesses += 1
            if !nodes[index].healthy {
                nodes[index].healthy = true
            }
        } else {
            nodes[index].consecutiveSuccesses = 0
            nodes[index].consecutiveFailures += 1
            if nodes[index].consecutiveFailures >= config.healthCheck.unhealthyThreshold {
                nodes[index].healthy = false
            }
        }
    }

    /// The outcome of an active health probe: `healthyThreshold` successes in a row bring a node back.
    public func recordProbe(node url: String, success: Bool, latencyMs: Double?) {
        lock.lock(); defer { lock.unlock() }
        guard let index = nodes.firstIndex(where: { $0.config.base == url }) else { return }
        if success {
            nodes[index].consecutiveFailures = 0
            nodes[index].consecutiveSuccesses += 1
            if let latencyMs {
                let previous = nodes[index].latencyMs ?? latencyMs
                nodes[index].latencyMs = previous * 0.7 + latencyMs * 0.3
            }
            if !nodes[index].healthy, nodes[index].consecutiveSuccesses >= config.healthCheck.healthyThreshold {
                nodes[index].healthy = true
            }
        } else {
            nodes[index].consecutiveSuccesses = 0
            nodes[index].consecutiveFailures += 1
            if nodes[index].consecutiveFailures >= config.healthCheck.unhealthyThreshold {
                nodes[index].healthy = false
            }
        }
    }

    /// Runs `operation` against the nodes in plan order until one answers: an attempt that fails with `retry` (no
    /// connection, a timeout, a 5xx, a 429) moves on to the next node, up to `maxAttempts`; `final` failures and
    /// successes end it. `attempts` caps it further (1 for requests that must not be repeated, like mutations).
    public func execute<T: Sendable>(
        attempts: Int? = nil,
        metrics: EdgeMetrics? = nil,
        classify: @Sendable (any Error) -> FailureKind = BackendCluster.classify,
        _ operation: @escaping @Sendable (String) async throws -> T
    ) async throws -> T {
        let order = plan()
        let limit = min(order.count, max(1, attempts ?? config.maxAttempts))
        var last: (any Error)?
        for url in order.prefix(limit) {
            let started = DispatchTime.now().uptimeNanoseconds
            do {
                let value = try await withTimeout(config.timeoutSeconds) { try await operation(url) }
                let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
                record(node: url, success: true, latencyMs: ms)
                metrics?.backendRequest(site: siteID, node: url, outcome: "ok")
                return value
            } catch {
                let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
                if classify(error) == .final {
                    record(node: url, success: true, latencyMs: ms)
                    metrics?.backendRequest(site: siteID, node: url, outcome: "final")
                    throw error
                }
                record(node: url, success: false, latencyMs: nil)
                metrics?.backendRequest(site: siteID, node: url, outcome: "failover")
                last = error
            }
        }
        throw BackendUnavailableError(site: siteID, attempts: limit, lastError: last.map { String(describing: $0) } ?? "no node")
    }

    /// The default classification: HTTP answers below 500 (except 429) are final, everything else is retried.
    public static let classify: @Sendable (any Error) -> FailureKind = { error in
        if let status = (error as? BackendHTTPError)?.status {
            return status >= 500 || status == 429 ? .retry : .final
        }
        if let status = ExponentialErrors.status(of: error) {
            return status >= 500 || status == 429 || status < 100 ? .retry : .final
        }
        return .retry
    }
}

/// A backend answer with an error status, from a pass-through request.
public struct BackendHTTPError: Error, Sendable, CustomStringConvertible {
    public let status: Int
    public let body: Data
    public let headers: [(String, String)]
    public var description: String { "backend answered \(status)" }
}

/// Runs `operation`, or throws `BackendTimeoutError` after `seconds` (and cancels it).
public func withTimeout<T: Sendable>(_ seconds: Double, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(max(0.001, seconds) * 1_000_000_000))
            throw BackendTimeoutError(seconds: seconds)
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { throw BackendTimeoutError(seconds: seconds) }
        return first
    }
}
