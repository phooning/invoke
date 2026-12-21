import Foundation
import os

// Signposts for the interaction pipeline. They cost a predictable branch when
// Instruments is not recording, and never carry query text or paths.
enum Trace {
    static let pipeline = OSSignposter(subsystem: "com.asynthetic.invoke", category: "Interaction")
}

// Fixed-size counters, kept in memory and shown only in the Diagnostics panel.
struct PresentationCounters: Equatable, Sendable {
    var presented = 0
    var dismissed = 0
    var publications = 0
    var rowUpdates = 0
    var rowCountChanges = 0
    var resizes = 0
    private(set) var invocations: [Double] = []

    mutating func invoked(milliseconds: Double) {
        if invocations.count == 64 { invocations.removeFirst() }
        invocations.append(milliseconds)
    }

    var summary: String {
        let sorted = invocations.sorted()
        let timing = sorted.isEmpty ? "none yet"
            : String(format: "median %.1f ms, slowest %.1f ms over the last %d", sorted[sorted.count / 2], sorted[sorted.count - 1], sorted.count)
        return """
        Shortcut to keyboard focus  \(timing)
        Presented \(presented), dismissed \(dismissed)
        Result updates \(publications), rows rewritten \(rowUpdates), row count changes \(rowCountChanges), resizes \(resizes)
        """
    }
}
