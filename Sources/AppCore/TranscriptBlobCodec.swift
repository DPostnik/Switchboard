import AgentContract
import Compression
import Foundation

/// Stored form of a `transcript:<id>` value: plain JSON, or `0x01` followed by raw deflate of the same JSON.
/// Any other content fails, so it never passes for an empty transcript.
enum TranscriptBlobCodec {
    static let deflateMarker: UInt8 = 0x01
    static let maxDecodedBytes = 128 * 1024 * 1024
    static let minCompressBytes = 512

    static var unreadable: ClientFailure {
        ClientFailure(L10n.text("Сохранённая история чата повреждена или записана более новой версией Switchboard.",
                                "The saved chat history is damaged or was written by a newer version of Switchboard."))
    }

    /// The stored form of `json`: compressed when that is smaller. Small and incompressible content stays plain, and so does
    /// JSON above `limit`, which `decode` would refuse to inflate.
    static func encode(_ json: Data, limit: Int = maxDecodedBytes) -> Data {
        guard json.count >= minCompressBytes, json.count <= limit else { return json }
        // One byte shorter than the JSON: a stream that does not fit saves nothing.
        var output = Data(count: json.count - 1)
        output[0] = deflateMarker
        let size: Int? = output.withUnsafeMutableBytes { target in
            json.withUnsafeBytes { raw in
                guard let source = raw.bindMemory(to: UInt8.self).baseAddress,
                      let destination = target.bindMemory(to: UInt8.self).baseAddress else { return nil }
                var stream = compression_stream(dst_ptr: destination, dst_size: 0, src_ptr: source, src_size: 0, state: nil)
                guard compression_stream_init(&stream, COMPRESSION_STREAM_ENCODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { return nil }
                defer { compression_stream_destroy(&stream) }
                stream.src_ptr = source; stream.src_size = raw.count
                stream.dst_ptr = destination + 1; stream.dst_size = target.count - 1
                var status = COMPRESSION_STATUS_OK
                while status == COMPRESSION_STATUS_OK, stream.dst_size > 0 {
                    status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                }
                return status == COMPRESSION_STATUS_END ? target.count - stream.dst_size : nil
            }
        }
        guard let size else { return json }
        return Data(output.prefix(size))
    }

    static func decode(_ stored: Data) throws -> Data { try decode(stored, limit: maxDecodedBytes) }

    /// Tests lower the limit.
    static func decode(_ stored: Data, limit: Int) throws -> Data {
        if stored.first == deflateMarker { return try inflate(stored.dropFirst(), limit: limit) }
        guard stored.first(where: { ![0x20, 0x09, 0x0A, 0x0D].contains($0) }) == UInt8(ascii: "{") else { throw unreadable }
        return stored
    }

    private static func inflate(_ input: Data, limit: Int) throws -> Data {
        let capacity = 1 << 18
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { buffer.deallocate() }
        return try input.withUnsafeBytes { raw in
            guard !raw.isEmpty, let source = raw.bindMemory(to: UInt8.self).baseAddress else { throw unreadable }
            var stream = compression_stream(dst_ptr: buffer, dst_size: 0, src_ptr: source, src_size: 0, state: nil)
            guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { throw unreadable }
            defer { compression_stream_destroy(&stream) }
            // The decoder swallows bytes after the end of the stream without a word. So the last byte is held back: a
            // stream that ends before it has trailing bytes.
            stream.src_ptr = source; stream.src_size = raw.count - 1
            var isLastByte = false
            var output = Data()
            while true {
                stream.dst_ptr = buffer; stream.dst_size = capacity
                let status = compression_stream_process(&stream, isLastByte ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                let produced = capacity - stream.dst_size
                guard status != COMPRESSION_STATUS_ERROR, output.count + produced <= limit else { throw unreadable }
                output.append(buffer, count: produced)
                if status == COMPRESSION_STATUS_END {
                    guard isLastByte else { throw unreadable }
                    return output
                }
                guard produced == 0, stream.src_size == 0 else { continue }
                // Nothing left to read or to write, but no end: the stream is truncated.
                guard !isLastByte else { throw unreadable }
                isLastByte = true
                stream.src_ptr = source + (raw.count - 1); stream.src_size = 1
            }
        }
    }
}
