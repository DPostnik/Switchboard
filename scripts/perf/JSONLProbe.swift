// 100 KB JSONL decode & framing benchmark (1 long line + many small lines).
// Built and run by scripts/perf/jsonl-bench.py; never touches app state.
import ContextCore
import Darwin
import Foundation

private func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
private func ms(_ start: UInt64, _ end: UInt64 = now()) -> Double { Double(end - start) / 1_000_000 }

private func makeLongLinePayload(targetBytes: Int) -> Data {
    var items: [[String: Any]] = []
    var approx = 0
    var i = 0
    while approx < targetBytes {
        let text = "line \(i): " + String(repeating: "payload token alpha beta gamma ", count: 8)
        items.append([
            "id": "item-\(i)",
            "kind": i % 2 == 0 ? "agentMessage" : "commandExecution",
            "index": i,
            "ok": i % 3 != 0,
            "score": Double(i) * 0.25,
            "text": text,
            "meta": ["nested": ["a": i, "b": true, "c": "value-\(i)"]]
        ])
        approx += text.utf8.count + 110
        i += 1
    }
    let root: [String: Any] = ["type": "snapshot", "turn": "turn-1", "items": items]
    var data = try! JSONSerialization.data(withJSONObject: root, options: [])
    data.append(0x0A)
    return data
}

private func makeSmallLinesPayload(targetBytes: Int) -> Data {
    var data = Data()
    var i = 0
    while data.count < targetBytes {
        let obj: [String: Any] = [
            "type": "delta",
            "seq": i,
            "thread": "thread-1",
            "turn": "turn-1",
            "item": "item-\(i % 4)",
            "text": "streaming delta chunk number \(i) with utf8 текст and tokens",
            "done": false
        ]
        var line = try! JSONSerialization.data(withJSONObject: obj, options: [])
        line.append(0x0A)
        data.append(line)
        i += 1
    }
    return data
}

private func jsonValueFromObject(_ object: Any) -> JSONValue {
    if object is NSNull { return .null }
    if let number = object as? NSNumber {
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
        return .number(number.doubleValue)
    }
    if let string = object as? String { return .string(string) }
    if let array = object as? [Any] { return .array(array.map(jsonValueFromObject)) }
    if let dict = object as? [String: Any] { return .object(dict.mapValues(jsonValueFromObject)) }
    return .null
}

private func benchCase(name: String, payload: Data, iterations: Int) throws -> [String: Any] {
    var decoderSamples: [Double] = []
    var serializationSamples: [Double] = []
    var lineCount = 0

    // Warmup
    var warmBuf = JSONLineBuffer()
    let warmLines = warmBuf.append(payload)
    lineCount = warmLines.count
    let decoder = JSONDecoder()
    for line in warmLines { if case .complete(let data) = line { _ = try decoder.decode(JSONValue.self, from: data) } }

    for _ in 0..<iterations {
        let t0 = now()
        var buf = JSONLineBuffer()
        for chunkStart in stride(from: 0, to: payload.count, by: 4096) {
            let chunkEnd = min(chunkStart + 4096, payload.count)
            for line in buf.append(Data(payload[chunkStart..<chunkEnd])) {
                if case .complete(let data) = line {
                    _ = try decoder.decode(JSONValue.self, from: data)
                }
            }
        }
        decoderSamples.append(ms(t0))

        let t1 = now()
        var buf2 = JSONLineBuffer()
        for chunkStart in stride(from: 0, to: payload.count, by: 4096) {
            let chunkEnd = min(chunkStart + 4096, payload.count)
            for line in buf2.append(Data(payload[chunkStart..<chunkEnd])) {
                if case .complete(let data) = line {
                    let raw = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
                    _ = jsonValueFromObject(raw)
                }
            }
        }
        serializationSamples.append(ms(t1))
    }

    func summary(_ values: [Double]) -> [String: Any] {
        let sorted = values.sorted()
        let med = sorted[sorted.count / 2]
        let absDevs = sorted.map { abs($0 - med) }.sorted()
        let mad = absDevs[absDevs.count / 2]
        return [
            "n": sorted.count,
            "median_ms": med,
            "min_ms": sorted.first ?? 0,
            "max_ms": sorted.last ?? 0,
            "rel_mad": med > 0 ? mad / med : 0,
            "samples_ms": values,
        ]
    }

    let decMed = decoderSamples.sorted()[decoderSamples.count / 2]
    let serMed = serializationSamples.sorted()[serializationSamples.count / 2]
    return [
        "name": name,
        "bytes": payload.count,
        "lines": lineCount,
        "json_decoder": summary(decoderSamples),
        "json_serialization": summary(serializationSamples),
        "speedup_x": serMed > 0 ? decMed / serMed : 0,
    ]
}

@main struct JSONLProbe {
    static func main() {
        let env = ProcessInfo.processInfo.environment
        guard let output = env["JSONL_PROBE_REPORT"] else {
            fputs("JSONL_PROBE_REPORT is not set\n", stderr)
            exit(2)
        }
        let iterations = Int(env["JSONL_PROBE_ITERATIONS"] ?? "") ?? 15
        do {
            let longPayload = makeLongLinePayload(targetBytes: 100 * 1024)
            let smallPayload = makeSmallLinesPayload(targetBytes: 100 * 1024)
            let cases: [[String: Any]] = [
                try benchCase(name: "long_line_100kb", payload: longPayload, iterations: iterations),
                try benchCase(name: "small_lines_100kb", payload: smallPayload, iterations: iterations),
            ]
            let report: [String: Any] = ["iterations": iterations, "cases": cases]
            let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: URL(fileURLWithPath: output))
        } catch {
            fputs("JSONLProbe failed: \(error)\n", stderr)
            exit(1)
        }
    }
}
