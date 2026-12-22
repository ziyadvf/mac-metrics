import Foundation
import AppKit

enum Metric: String, CaseIterable, Identifiable, Sendable {
    case cpu = "CPU"
    case gpu = "GPU"
    case memory = "RAM"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .cpu: "cpu"
        case .gpu: "display"
        case .memory: "memorychip"
        }
    }

    var tint: String {
        switch self {
        case .cpu: "cyan"
        case .gpu: "purple"
        case .memory: "mint"
        }
    }
}

struct ProcessStart: Equatable {
    let seconds: UInt64
    let microseconds: UInt64
}

struct ProcessUsage: Identifiable, Equatable {
    let pid: Int32
    let name: String
    let value: Double
    let detail: String
    let icon: NSImage?
    var start: ProcessStart? = nil
    var isRunning = true
    var id: Int32 { pid }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.pid == rhs.pid && lhs.start == rhs.start && lhs.name == rhs.name && lhs.value == rhs.value && lhs.detail == rhs.detail && lhs.isRunning == rhs.isRunning
    }
}

struct ProcessListOrder {
    static func reconcile(current: [ProcessUsage], incoming: [ProcessUsage], preserveOrder: Bool) -> [ProcessUsage] {
        guard preserveOrder else { return incoming }
        let updated = Dictionary(uniqueKeysWithValues: incoming.map { ($0.pid, $0) })
        let existingIDs = Set(current.map(\.pid))
        let stable = current.compactMap { process -> ProcessUsage? in
            if let refreshed = updated[process.pid] { return refreshed }
            guard process.isRunning else { return nil }
            var ended = process
            ended.isRunning = false
            return ended
        }
        return stable + incoming.filter { !existingIDs.contains($0.pid) }
    }
}

enum CPUCoreType: String, Identifiable {
    case performance = "Performance"
    case efficiency = "Efficiency"
    case standard = "CPU"

    var id: String { rawValue }
}

struct CPUCoreGroup: Identifiable {
    let type: CPUCoreType
    let usage: [Double]

    var id: CPUCoreType { type }
}

struct MetricSnapshot {
    var cpuPercent: Double?
    var gpuPercent: Double?
    var gpuSource: String?
    var memoryPercent: Double?
    var memoryUsed: UInt64 = 0
    var memoryTotal: UInt64 = 0
    var memoryApps: UInt64 = 0
    var memoryWired: UInt64 = 0
    var memoryCompressed: UInt64 = 0
    var swapUsed: UInt64?
    var swapTotal: UInt64?
    var cpuCoreGroups: [CPUCoreGroup] = []
    var updatedAt = Date()
    var processUsage: [Metric: [ProcessUsage]] = [:]
    var gpuProcessNote = "Per-process GPU activity is not exposed by a public macOS API."
}
