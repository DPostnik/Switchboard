import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Testing
import TestSupport
@testable import AppCore

private func jpegFixture() throws -> Data {
    let context = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
                                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    let image = try #require(context.makeImage())
    let output = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    #expect(CGImageDestinationFinalize(destination))
    return output as Data
}
private func photoCommand(_ photos: [RemotePhoto], kind: String = "send") -> RemoteCommand {
    RemoteCommand(owner: UUID().uuidString, device: UUID().uuidString, project: UUID().uuidString,
                  chat: "chat", kind: kind, photos: photos)
}
@Test func mobilePhotosValidateAndMaterializeWithoutOverwriting() throws {
    let data = try jpegFixture()
    let photo = RemotePhoto(data: data)
    let command = photoCommand([photo])
    try command.validate() // Sending a photo without a caption is valid.
    let decoded = try JSONDecoder().decode(RemoteCommand.self, from: JSONEncoder().encode(command))
    #expect(decoded.photos == [photo])
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let prompt = try decoded.photoPrompt(directory: directory)
    let file = directory.appendingPathComponent(command.id).appendingPathComponent(photo.id.uuidString + ".jpg")
    #expect(prompt.contains(file.path))
    #expect(try Data(contentsOf: file) == data)
    #expect(throws: (any Error).self) { try command.photoPrompt(directory: directory) }
    #expect(try Data(contentsOf: file) == data)
}
@Test func mobilePhotosRejectInvalidOrExcessPayloadsAndKeepOldCommandsCompatible() throws {
    let photo = RemotePhoto(data: try jpegFixture())
    #expect(throws: RemoteFailure.self) { try photoCommand([photo], kind: "stop").validate() }
    #expect(throws: RemoteFailure.self) { try photoCommand([photo, photo]).validate() }
    #expect(throws: RemoteFailure.self) { try photoCommand((0..<5).map { _ in RemotePhoto(data: photo.data) }).validate() }
    #expect(throws: RemoteFailure.self) { try RemotePhoto(data: Data([0xff, 0xd8, 0xff, 0])).validate() }
    #expect(throws: RemoteFailure.self) { try RemotePhoto(data: Data(repeating: 0, count: RemotePhoto.maximumBytes + 1)).validate() }
    var old = photoCommand([]); old.text = "legacy"
    let bytes = try JSONEncoder().encode(old)
    #expect(!String(decoding: bytes, as: UTF8.self).contains("photos"))
    try JSONDecoder().decode(RemoteCommand.self, from: bytes).validate()
}

@Test func photoPromptPutsMarkedPhotosInPlaceAndListsTheRest() throws {
    let data = try jpegFixture()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    func prompt(_ text: String, count: Int) throws -> (text: String, paths: [String]) {
        var command = photoCommand((0..<count).map { _ in RemotePhoto(data: data) })
        command.text = text
        let folder = directory.appendingPathComponent(command.id)
        return (try command.photoPrompt(directory: directory), command.photos!.map { folder.appendingPathComponent($0.id.uuidString + ".jpg").path })
    }
    let russian = try prompt("Сравни [Фото 2] и [Фото #1] 👀", count: 2)
    #expect(russian.text == "Сравни \(russian.paths[1]) и \(russian.paths[0]) 👀")
    let mixed = try prompt("[Image 1], [Image #1], [Фото #2]", count: 2)
    #expect(mixed.text == "\(mixed.paths[0]), \(mixed.paths[0]), \(mixed.paths[1])")

    let partial = try prompt("See [Image 2]; keep [Image 0], [Image 4], [Фото 99999999999999999999] and [image 1]", count: 3)
    #expect(partial.text.hasPrefix("See \(partial.paths[1]); keep [Image 0], [Image 4], [Фото 99999999999999999999] and [image 1]\n\n"))
    #expect(partial.text.hasSuffix(":\n\(partial.paths[0])\n\(partial.paths[2])"))
    #expect(partial.text.components(separatedBy: partial.paths[1]).count == 2)

    let plain = try prompt("Look", count: 2)
    #expect(plain.text.hasPrefix("Look\n\n") && plain.text.hasSuffix(":\n" + plain.paths.joined(separator: "\n")))
}

@Test func anyFileNamesAreSafeBasenames() {
    let type = RemoteAttachmentManifest.anyFileType
    for name in ["report.pdf", "Договор 1.docx", "notes.txt", "Makefile", "archive.tar.gz", String(repeating: "a", count: 255)] {
        #expect(RemoteAttachmentManifest.validName(name, type: type), "\(name)")
    }
    for name in ["", ".", "..", ".env", ".\u{301}env", "../a.txt", "a/b.txt", "a/\u{301}b.txt", "a\\b.txt", "a\nb.txt", "a\0.txt", "a\u{7F}.txt",
                 String(repeating: "a", count: 256), String(repeating: "я", count: 128)] {
        #expect(!RemoteAttachmentManifest.validName(name, type: type), "\(name.debugDescription)")
    }
    // The other types still need their own extension.
    #expect(RemoteAttachmentManifest.validName("a.png", type: "image/png"))
    #expect(!RemoteAttachmentManifest.validName("a.pdf", type: "image/png"))
}

@Test func attachmentSchemaVersionReadsTheCloudFunction() async throws {
    let recorder = PushRecorder(), host = UUID().uuidString.lowercased() + ".invalid"
    let api = try pushAPI(recorder, host: host)
    defer { PushURLProtocol.registry.set(host, nil) }
    for (body, version) in [("1", 1), ("2", 2), ("[]", 0), ("", 0)] {
        recorder.lock.withLock { recorder.response = Data(body.utf8) }
        #expect(await api.attachmentSchemaVersion() == version)
        #expect(await api.attachmentSchemaReady() == (version > 0))
    }
    recorder.lock.withLock { recorder.response = Data("2".utf8); recorder.status = 404 }
    #expect(await api.attachmentSchemaVersion() == 0)
}

@Test func anyFileIsReceivedOnlyWithExactBytes() async throws {
    let recorder = PushRecorder(), host = UUID().uuidString.lowercased() + ".invalid"
    let api = try pushAPI(recorder, host: host)
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { PushURLProtocol.registry.set(host, nil); try? FileManager.default.removeItem(at: directory) }
    let command = photoCommand([])

    /// Serves one stored file; `size` and `hash` replace what the cloud row says about it.
    func receive(_ name: String, _ data: Data, type: String = RemoteAttachmentManifest.anyFileType, size: Int? = nil, hash: String? = nil) async throws -> URL {
        let id = UUID(), key = id.uuidString.lowercased()
        let row = RemoteAttachmentManifest(id: id, owner: UUID(uuidString: command.owner)!, device: UUID(uuidString: command.device)!, project: command.project,
            chat: command.chat, command_id: UUID(uuidString: command.id)!, ordinal: 0, direction: "upload", media_type: type, byte_count: size ?? data.count,
            sha256: hash ?? SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), state: "ready")
        let rows = try JSONEncoder().encode([row]), receipt = try JSONEncoder().encode([["id": id]])
        recorder.lock.withLock {
            recorder.requests = []
            recorder.respond = { url in
                if url.contains("select=id") { return receipt }
                if url.contains("/rest/") { return rows }
                guard let part = Int(url.split(separator: "/").last!) else { return Data(name.utf8) }
                return Data(data.dropFirst(part * RemoteAttachmentManifest.chunkSize).prefix(RemoteAttachmentManifest.chunkSize))
            }
        }
        _ = try await api.receiveAttachment(id, ordinal: 0, command: command, directory: directory)
        return directory.appendingPathComponent(key).appendingPathComponent(name)
    }
    let twoChunks = Data(repeating: 7, count: RemoteAttachmentManifest.chunkSize + 3)
    for (name, data) in [("a.txt", Data("x".utf8)), ("Отчёт.pdf", Data("%PDF-1.7 text".utf8)), ("run.sh", Data("#!/bin/sh\n".utf8)), ("big.docx", twoChunks)] {
        let file = try await receive(name, data)
        #expect(try Data(contentsOf: file) == data)
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
    }
    let stored = try FileManager.default.contentsOfDirectory(atPath: directory.path).count
    let note = Data("note".utf8)
    for name in [".env", "../a.txt", "a\nb.txt"] {
        await #expect(throws: RemoteFailure.self) { try await receive(name, note) }
    }
    await #expect(throws: RemoteFailure.self) { try await receive("a.txt", note, size: 5) }
    await #expect(throws: RemoteFailure.self) { try await receive("a.txt", note, hash: String(repeating: "0", count: 64)) }
    // Known types are still checked by their first bytes.
    await #expect(throws: RemoteFailure.self) { try await receive("a.png", Data("not a picture".utf8), type: "image/png") }
    await #expect(throws: RemoteFailure.self) { try await receive("a.bin", note, size: RemoteAttachmentManifest.maximumAnyFileBytes + 1) }
    #expect(recorder.lock.withLock { recorder.requests.count } == 1, "a file over the limit is refused before any download")
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == stored)
}
