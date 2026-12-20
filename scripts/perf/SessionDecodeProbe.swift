// Measures decode latency and peak phys_footprint for a Claude session JSON file
// comparing Data(contentsOf:) vs Data(contentsOf:, options: .mappedIfSafe).
import Darwin
import Foundation

private func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
private func ms(_ start: UInt64, _ end: UInt64 = now()) -> Double { Double(end - start) / 1_000_000 }

private func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let res = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return res == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}

private func peakFootprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let res = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return res == KERN_SUCCESS ? Double(info.ledger_phys_footprint_peak) / 1_048_576 : -1
}

@main struct SessionDecodeProbe {
    static func main() {
        let env = ProcessInfo.processInfo.environment
        guard let filePath = env["SESSION_PROBE_FILE"],
              let mode = env["SESSION_PROBE_MODE"],
              let output = env["SESSION_PROBE_REPORT"] else {
            fputs("SESSION_PROBE_FILE, SESSION_PROBE_MODE, SESSION_PROBE_REPORT required\n", stderr)
            exit(2)
        }
        let url = URL(fileURLWithPath: filePath)
        let before = footprintMB()
        let t0 = now()
        do {
            let data: Data
            if mode == "mapped" {
                data = try Data(contentsOf: url, options: .mappedIfSafe)
            } else {
                data = try Data(contentsOf: url)
            }
            let afterRead = footprintMB()
            let tRead = ms(t0)
            let obj = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
            let afterParse = footprintMB()
            let tTotal = ms(t0)
            let peak = peakFootprintMB()
            let count: Int
            if let arr = obj as? [Any] { count = arr.count }
            else if let dict = obj as? [String: Any] { count = dict.count }
            else { count = 1 }
            let report: [String: Any] = [
                "mode": mode,
                "file_bytes": data.count,
                "top_level_count": count,
                "read_ms": tRead,
                "total_ms": tTotal,
                "footprint_before_mb": before,
                "footprint_after_read_mb": afterRead,
                "footprint_after_parse_mb": afterParse,
                "footprint_peak_mb": peak,
            ]
            let encoded = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            try encoded.write(to: URL(fileURLWithPath: output))
        } catch {
            fputs("SessionDecodeProbe failed: \(error)\n", stderr)
            exit(1)
        }
    }
}
