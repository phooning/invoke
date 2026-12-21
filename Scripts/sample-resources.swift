#!/usr/bin/swift
import AppKit
import Darwin
import Foundation

let identifier = "com.asynthetic.invoke"
var interval: Double = 10
var sampleLimit: Int?
var bundlePath: String?

func usage(_ status: Int32) -> Never {
    let text = "Usage: Scripts/sample-resources.swift [--app /path/to/invoke.app] [--interval seconds] [--samples count]\n"
    (status == 0 ? FileHandle.standardOutput : .standardError).write(Data(text.utf8))
    exit(status)
}

var arguments = CommandLine.arguments.dropFirst().makeIterator()
while let option = arguments.next() {
    if option == "--help" { usage(0) }
    guard let value = arguments.next() else { usage(2) }
    switch option {
    case "--app":
        bundlePath = URL(fileURLWithPath: value).resolvingSymlinksInPath().path
    case "--interval":
        guard let seconds = Double(value), (1...86_400).contains(seconds) else { usage(2) }
        interval = seconds
    case "--samples":
        guard let count = Int(value), count > 0 else { usage(2) }
        sampleLimit = count
    default: usage(2)
    }
}

struct Usage {
    let pid: pid_t
    let time = DispatchTime.now().uptimeNanoseconds
    let start: UInt64
    let cpuTicks: UInt64
    let footprint: UInt64
    let resident: UInt64
    let threads: Int32?

    init?(_ pid: pid_t) {
        var task = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.stride)
        let read = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &task, size)
        var usage = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        guard status == 0 else { return nil }
        self.pid = pid
        start = usage.ri_proc_start_abstime
        cpuTicks = usage.ri_user_time + usage.ri_system_time
        footprint = usage.ri_phys_footprint
        resident = usage.ri_resident_size
        threads = read == size ? task.pti_threadnum : nil
    }

    func cpuPercent(since previous: Usage?) -> String {
        guard let previous, pid == previous.pid, start == previous.start,
              time > previous.time, cpuTicks >= previous.cpuTicks else { return "" }
        var base = mach_timebase_info_data_t()
        guard mach_timebase_info(&base) == KERN_SUCCESS, base.denom != 0 else { return "" }
        let nanoseconds = Double(cpuTicks - previous.cpuTicks) * Double(base.numer) / Double(base.denom)
        return String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"),
                      nanoseconds / Double(time - previous.time) * 100)
    }
}

let timestamp = ISO8601DateFormatter()
timestamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
func write(_ cells: [String]) {
    FileHandle.standardOutput.write(Data((cells.joined(separator: ",") + "\n").utf8))
}

write(["timestamp_utc", "bundle_id", "pid", "process_start_mach_ticks", "physical_footprint_bytes",
       "resident_bytes", "cpu_percent_of_one_core", "thread_count", "status"])
var previous: Usage?
var count = 0
while true {
    previous = autoreleasepool {
        let time = timestamp.string(from: Date())
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: identifier).filter { app in
            guard !app.isTerminated else { return false }
            guard let bundlePath else { return true }
            return app.bundleURL?.resolvingSymlinksInPath().path == bundlePath
        }
        guard running.count == 1, let app = running.first else {
            write([time, identifier, "", "", "", "", "", "", running.isEmpty ? "waiting" : "ambiguous"])
            return nil
        }
        let pid = app.processIdentifier
        guard let usage = Usage(pid), !app.isTerminated else {
            write([time, identifier, String(pid), "", "", "", "", "", "unavailable"])
            return nil
        }
        write([time, identifier, String(pid), String(usage.start), String(usage.footprint), String(usage.resident),
               usage.cpuPercent(since: previous), usage.threads.map(String.init) ?? "", "ok"])
        return usage
    }
    count += 1
    if count == sampleLimit { break }
    let nextSample = Date(timeIntervalSinceNow: interval)
    let wake = Timer(fire: nextSample, interval: 0, repeats: false) { _ in }
    RunLoop.current.add(wake, forMode: .default)
    RunLoop.current.run(until: nextSample)
    wake.invalidate()
}
