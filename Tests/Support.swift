import Foundation
import Dispatch
import Darwin

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

struct Skip: Error { let reason: String }

func require(_ condition: @autoclosure () throws -> Bool, _ message: String = "assertion failed",
                     file: StaticString = #fileID, line: UInt = #line) throws {
    if try !condition() { throw Failure("\(file):\(line) \(message)") }
}

// For conditions that await, which an autoclosure cannot hold.
func verify(_ condition: Bool, _ message: String = "assertion failed", file: StaticString = #fileID, line: UInt = #line) throws {
    if !condition { throw Failure("\(file):\(line) \(message)") }
}

final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var state: Value
    init(_ state: Value) { self.state = state }
    var value: Value { lock.withLock { state } }
    func mutate(_ operation: (inout Value) -> Void) { lock.withLock { operation(&state) } }
}

struct Fixture {
    let root: URL

    init() throws {
        root = URL(fileURLWithPath: "/private/tmp/invoke-qualification-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    func file(_ path: String, text: String = "", mode: Int? = nil) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        if let mode { try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path) }
        return url
    }

    func clean() { try? FileManager.default.removeItem(at: root) }
}

struct ResourceSample {
    let timestamp: UInt64
    let cpuSeconds: Double
    let footprint: Double
    let resident: Double

    static func capture() throws -> Self {
        var vm = task_vm_info_data_t()
        let capacity = MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride
        var count = mach_msg_type_number_t(capacity)
        let status = withUnsafeMutablePointer(to: &vm) { address in
            address.withMemoryRebound(to: integer_t.self, capacity: capacity) { words in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), words, &count)
            }
        }
        try require(status == KERN_SUCCESS, "task_info failed")
        var usage = rusage()
        try require(getrusage(RUSAGE_SELF, &usage) == 0, "getrusage failed")
        func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000 }
        return Self(timestamp: DispatchTime.now().uptimeNanoseconds,
                    cpuSeconds: seconds(usage.ru_utime) + seconds(usage.ru_stime),
                    footprint: Double(vm.phys_footprint) / 1_048_576, resident: Double(vm.resident_size) / 1_048_576)
    }

    func describe(from initial: Self, label: String) {
        let elapsed = Double(timestamp - initial.timestamp) / 1_000_000_000
        let cpu = (cpuSeconds - initial.cpuSeconds) / elapsed * 100
        print(String(format: "METRIC %@ elapsed=%.3fs average_cpu=%.4f%% physical=%.3f→%.3fMiB resident=%.3f→%.3fMiB",
                     label, elapsed, cpu, initial.footprint, footprint, initial.resident, resident))
    }
}

func milliseconds(since start: UInt64) -> Double {
    Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
}

func statistics(_ name: String, _ samples: [Double]) {
    guard !samples.isEmpty else { print("METRIC \(name) n=0"); return }
    let ordered = samples.sorted()
    func percentile(_ fraction: Double) -> String {
        String(format: "%.3f", ordered[max(0, Int(ceil(Double(ordered.count) * fraction)) - 1)])
    }
    // Fewer than 100 samples cannot support a 99th percentile.
    let p99 = ordered.count >= 100 ? " p99=\(percentile(0.99))ms" : ""
    print("METRIC \(name) n=\(ordered.count) p50=\(percentile(0.5))ms p95=\(percentile(0.95))ms\(p99) max=\(percentile(1))ms")
}
