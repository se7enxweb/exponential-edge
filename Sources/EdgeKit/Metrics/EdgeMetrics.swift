// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

public enum EdgeVersion {
    public static let current = "0.1.0"
}

/// Counters, gauges and one latency histogram in the Prometheus text format (version 0.0.4), without a dependency.
public final class EdgeMetrics: @unchecked Sendable {
    private let lock = NSLock()
    private var counters: [String: [String: Double]] = [:]
    private var gauges: [String: [String: Double]] = [:]
    private var histogramCounts: [String: [Int]] = [:]
    private var histogramSums: [String: Double] = [:]
    private var help: [String: (String, String)] = [:]
    public static let buckets: [Double] = [0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10]

    public init() {
        describe("edge_requests_total", "counter", "Requests answered, by site, status class and cache outcome.")
        describe("edge_request_duration_seconds", "histogram", "Time to answer a request, by site.")
        describe("edge_backend_requests_total", "counter", "Backend attempts, by site, node and outcome (ok, final, failover).")
        describe("edge_backend_node_healthy", "gauge", "1 when the node takes traffic, 0 when it is out.")
        describe("edge_backend_node_latency_ms", "gauge", "Smoothed latency of the node.")
        describe("edge_cache_events_total", "counter", "Cache lookups and changes, by site and event.")
        describe("edge_webhooks_total", "counter", "Webhook deliveries, by site and result.")
        describe("edge_static_renders_total", "counter", "Static pages rendered, by site and trigger.")
        describe("edge_rate_limited_total", "counter", "Requests refused by the rate limit, by site.")
        describe("edge_config_reloads_total", "counter", "Configuration reloads, by result.")
        describe("edge_info", "gauge", "Version of this instance.")
        gauge("edge_info", ["version": EdgeVersion.current], 1)
    }

    private func describe(_ name: String, _ type: String, _ text: String) {
        help[name] = (type, text)
    }

    static func labelString(_ labels: [String: String]) -> String {
        if labels.isEmpty { return "" }
        let parts = labels.keys.sorted().map { key -> String in
            let value = labels[key]!.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: "\\n")
            return "\(key)=\"\(value)\""
        }
        return "{" + parts.joined(separator: ",") + "}"
    }

    public func increment(_ name: String, _ labels: [String: String] = [:], by value: Double = 1) {
        let key = EdgeMetrics.labelString(labels)
        lock.lock(); defer { lock.unlock() }
        counters[name, default: [:]][key, default: 0] += value
    }

    public func gauge(_ name: String, _ labels: [String: String] = [:], _ value: Double) {
        let key = EdgeMetrics.labelString(labels)
        lock.lock(); defer { lock.unlock() }
        gauges[name, default: [:]][key] = value
    }

    public func observe(site: String, seconds: Double) {
        let key = EdgeMetrics.labelString(["site": site])
        lock.lock(); defer { lock.unlock() }
        var counts = histogramCounts[key] ?? Array(repeating: 0, count: EdgeMetrics.buckets.count + 1)
        for (index, bound) in EdgeMetrics.buckets.enumerated() where seconds <= bound {
            counts[index] += 1
        }
        counts[EdgeMetrics.buckets.count] += 1
        histogramCounts[key] = counts
        histogramSums[key, default: 0] += seconds
    }

    public func value(_ name: String, _ labels: [String: String] = [:]) -> Double {
        let key = EdgeMetrics.labelString(labels)
        lock.lock(); defer { lock.unlock() }
        return counters[name]?[key] ?? gauges[name]?[key] ?? 0
    }

    func backendRequest(site: String, node: String, outcome: String) {
        increment("edge_backend_requests_total", ["site": site, "node": node, "outcome": outcome])
    }

    /// The exposition text.
    public func render() -> String {
        lock.lock(); defer { lock.unlock() }
        var out = ""
        let names = Set(counters.keys).union(gauges.keys).union(histogramCounts.isEmpty ? [] : ["edge_request_duration_seconds"]).sorted()
        for name in names {
            if let entry = help[name] {
                out += "# HELP \(name) \(entry.1)\n# TYPE \(name) \(entry.0)\n"
            }
            if name == "edge_request_duration_seconds" {
                for key in histogramCounts.keys.sorted() {
                    let counts = histogramCounts[key]!
                    let inner = key.isEmpty ? "" : String(key.dropFirst().dropLast()) + ","
                    for (index, bound) in EdgeMetrics.buckets.enumerated() {
                        out += "\(name)_bucket{\(inner)le=\"\(format(bound))\"} \(counts[index])\n"
                    }
                    out += "\(name)_bucket{\(inner)le=\"+Inf\"} \(counts[EdgeMetrics.buckets.count])\n"
                    out += "\(name)_sum\(key) \(format(histogramSums[key] ?? 0))\n"
                    out += "\(name)_count\(key) \(counts[EdgeMetrics.buckets.count])\n"
                }
                continue
            }
            for (key, value) in (counters[name] ?? gauges[name] ?? [:]).sorted(by: { $0.key < $1.key }) {
                out += "\(name)\(key) \(format(value))\n"
            }
        }
        return out
    }

    private func format(_ value: Double) -> String {
        if value == value.rounded(), abs(value) < 1e15 { return String(Int64(value)) }
        return String(value)
    }
}
