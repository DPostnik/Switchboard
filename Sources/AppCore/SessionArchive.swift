import CryptoKit
import Foundation

/// The encrypted archive of one CLI session.
///
/// Payload: one gzip member with the length of the manifest (UInt32, little endian), the manifest as JSON and the bytes of its
/// files in order. File: `SWS1`, the key ID (16 ASCII digits), a random salt (32) and the payload in chunks of 1 MiB, each
/// sealed with AES-256-GCM. The key of a file is derived from the salt, so a nonce needs only the index of the chunk and the
/// flag of the last one. A missing, moved or added chunk therefore fails, and nothing is unpacked before every chunk passed.
public enum SessionArchive {
    /// Uncompressed. Larger sessions stay on the Mac.
    public static let maximumBytes: Int64 = 512 << 20
    static let magic = Data("SWS1".utf8)
    private static let keyIDLength = 16, saltLength = 32, tagLength = 16, chunk = 1 << 20
    static let headerLength = 4 + keyIDLength + saltLength
    private static let manifestLimit = 16 << 20

    public struct Manifest: Codable, Equatable, Sendable {
        public struct File: Codable, Equatable, Sendable {
            public var path: String
            public var size: Int64
            public var sha256: String
        }
        public var schemaVersion = 1
        public var keyID: String
        public var chatID: String
        public var nativeSessionID: String
        public var files: [File]
    }
    public struct Summary: Equatable, Sendable {
        /// Of the encrypted file.
        public let sha256: String
        public let compressedBytes: Int64
        public let originalBytes: Int64
    }

    /// `checkpoint` runs between chunks and may throw to stop the work. The plain payload stays beside `archive` until the end,
    /// so the folder must be private; the caller deletes it after a failure.
    static func create(at archive: URL, files: [(path: String, url: URL)], chatID: String, nativeSessionID: String, key: SymmetricKey,
                       limit: Int64 = maximumBytes, checkpoint: () throws -> Void = {}) throws -> Summary {
        var total: Int64 = 0
        let keyID = SQLiteBackupCrypto.keyID(for: key)
        let entries = try files.map { path, url in
            try checkpoint()
            guard isSafe(path) else { throw SQLiteBackupError.archive("path") }
            let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
            guard size <= limit - total else { throw SQLiteBackupError.tooLarge }
            let (measured, digest) = try SQLiteBackupArchive.measure(url)
            total += measured
            return Manifest.File(path: path, size: measured, sha256: digest)
        }
        guard total <= limit else { throw SQLiteBackupError.tooLarge }
        let manifest = try JSONEncoder().encode(Manifest(keyID: keyID, chatID: chatID, nativeSessionID: nativeSessionID, files: entries))
        guard manifest.count <= manifestLimit else { throw SQLiteBackupError.tooLarge }

        let payload = archive.appendingPathExtension("payload")
        defer { try? FileManager.default.removeItem(at: payload) }
        let writer = try GzipWriter(payload)
        try writer.write(withUnsafeBytes(of: UInt32(manifest.count).littleEndian) { Data($0) })
        try writer.write(manifest)
        for (entry, file) in zip(entries, files) {
            let input = try FileHandle(forReadingFrom: file.url)
            defer { try? input.close() }
            var digest = SHA256(), size: Int64 = 0
            try SQLiteBackupArchive.chunks(of: input) {
                try checkpoint()
                digest.update(data: $0); size += Int64($0.count)
                guard size <= entry.size else { throw SQLiteBackupError.archive("changed file") }
                try writer.write($0)
            }
            guard size == entry.size, hex(digest.finalize()) == entry.sha256 else { throw SQLiteBackupError.archive("changed file") }
        }
        try writer.finish()
        let (compressed, digest) = try seal(payload, to: archive, key: key, keyID: keyID, checkpoint: checkpoint)
        return Summary(sha256: digest, compressedBytes: compressed, originalBytes: total)
    }

    /// Unpacks into the empty `folder` and verifies everything. The caller deletes `folder` after a failure.
    @discardableResult
    static func extract(_ archive: URL, to folder: URL, key: SymmetricKey, limit: Int64 = maximumBytes, checkpoint: () throws -> Void = {}) throws -> Manifest {
        let payload = archive.appendingPathExtension("payload")
        defer { try? FileManager.default.removeItem(at: payload) }
        let keyID = try open(archive, to: payload, key: key, checkpoint: checkpoint)
        let input = try GzipReader(payload)
        defer { input.close() }
        let length = Int(try input.read(4).enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) })
        guard length <= manifestLimit else { throw SQLiteBackupError.archive("manifest size") }
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: input.read(length)), manifest.schemaVersion == 1, manifest.keyID == keyID else {
            throw SQLiteBackupError.archive("manifest")
        }
        var left = limit
        for file in manifest.files {
            guard isSafe(file.path), file.size >= 0 else { throw SQLiteBackupError.archive("path") }
            guard file.size <= left else { throw SQLiteBackupError.tooLarge }
            left -= file.size
        }
        for file in manifest.files {
            let target = folder.appendingPathComponent(file.path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            // Two entries can be one file on a volume that ignores case.
            try Data().write(to: target, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
            let output = try FileHandle(forWritingTo: target)
            defer { try? output.close() }
            var digest = SHA256(), size = file.size
            while size > 0 {
                try checkpoint()
                try autoreleasepool {
                    let data = try input.read(Int(min(size, Int64(chunk))))
                    digest.update(data: data); try output.write(contentsOf: data)
                    size -= Int64(data.count)
                }
            }
            guard hex(digest.finalize()) == file.sha256 else { throw SQLiteBackupError.archive("checksum") }
        }
        try input.finish()
        return manifest
    }

    private static func isSafe(_ path: String) -> Bool {
        !path.contains("\0") && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !["", ".", ".."].contains($0) }
    }

    // MARK: encryption

    private static func fileKey(_ key: SymmetricKey, salt: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: salt, info: magic, outputByteCount: 32)
    }
    private static func nonce(_ index: UInt64, isLast: Bool) throws -> AES.GCM.Nonce {
        try AES.GCM.Nonce(data: Data([isLast ? 1 : 0, 0, 0, 0]) + withUnsafeBytes(of: index.bigEndian) { Data($0) })
    }
    private static func length(_ file: FileHandle) throws -> UInt64 {
        let length = try file.seekToEnd()
        try file.seek(toOffset: 0)
        return length
    }

    private static func seal(_ payload: URL, to archive: URL, key: SymmetricKey, keyID: String, checkpoint: () throws -> Void) throws -> (Int64, String) {
        let input = try FileHandle(forReadingFrom: payload)
        defer { try? input.close() }
        guard FileManager.default.createFile(atPath: archive.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        let output = try FileHandle(forWritingTo: archive)
        defer { try? output.close() }
        let salt = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let header = magic + Data(keyID.utf8) + salt, fileKey = fileKey(key, salt: salt)
        var digest = SHA256(), size = Int64(header.count), left = try length(input), index: UInt64 = 0
        digest.update(data: header); try output.write(contentsOf: header)
        while left > 0 {
            try checkpoint()
            try autoreleasepool {
                guard let data = try input.read(upToCount: chunk), !data.isEmpty, UInt64(data.count) <= left else { throw SQLiteBackupError.archive("changed file") }
                left -= UInt64(data.count)
                let box = try AES.GCM.seal(data, using: fileKey, nonce: nonce(index, isLast: left == 0), authenticating: header)
                let sealed = box.ciphertext + box.tag
                digest.update(data: sealed); try output.write(contentsOf: sealed)
                size += Int64(sealed.count); index += 1
            }
        }
        try output.synchronize()
        return (size, hex(digest.finalize()))
    }

    /// Decrypts to `payload` and returns the key ID of the header.
    private static func open(_ archive: URL, to payload: URL, key: SymmetricKey, checkpoint: () throws -> Void) throws -> String {
        let input = try FileHandle(forReadingFrom: archive)
        defer { try? input.close() }
        var left = try length(input)
        guard left > UInt64(headerLength + tagLength), let header = try input.read(upToCount: headerLength), header.count == headerLength,
              header.starts(with: magic) else { throw SQLiteBackupError.archive("header") }
        left -= UInt64(headerLength)
        let keyID = String(decoding: header.dropFirst(magic.count).prefix(keyIDLength), as: UTF8.self)
        guard keyID == SQLiteBackupCrypto.keyID(for: key) else { throw SQLiteBackupError.keyMissing }
        guard FileManager.default.createFile(atPath: payload.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        let output = try FileHandle(forWritingTo: payload)
        defer { try? output.close() }
        let fileKey = fileKey(key, salt: Data(header.suffix(saltLength)))
        var index: UInt64 = 0
        while left > 0 {
            try checkpoint()
            try autoreleasepool {
                guard let data = try input.read(upToCount: chunk + tagLength), data.count > tagLength, UInt64(data.count) <= left else { throw SQLiteBackupError.decryption }
                left -= UInt64(data.count)
                do {
                    let box = try AES.GCM.SealedBox(nonce: nonce(index, isLast: left == 0), ciphertext: data.dropLast(tagLength), tag: data.suffix(tagLength))
                    try output.write(contentsOf: AES.GCM.open(box, using: fileKey, authenticating: header))
                } catch is CryptoKitError { throw SQLiteBackupError.decryption }
                index += 1
            }
        }
        return keyID
    }
}
