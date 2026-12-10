import CryptoKit
import Foundation
import os
import ContextCore

/// A nightly pass applies only to the exact native executable selected inside Switchboard's managed install.
enum CodexVerifiedInstall {
    struct Receipt: Decodable { let version: String; let sha256: String }
    private struct CacheKey: Hashable, Sendable {
        let binaryPath: String
        let binarySize: Int64
        let binaryModified: TimeInterval
        let receiptPath: String
        let receiptModified: TimeInterval
    }
    private static let cache = OSAllocatedUnfairLock<[CacheKey: String?]>(initialState: [:])

    static func version(of binary: URL, selected: URL, root: URL = Locations.agentsHome.appendingPathComponent("codex")) -> String? {
        guard selected.standardizedFileURL.path == root.appendingPathComponent("bin/codex").standardizedFileURL.path,
              binary.path.hasPrefix(root.resolvingSymlinksInPath().path + "/"), binary.lastPathComponent == "codex" else { return nil }
        let receiptURL = binary.deletingLastPathComponent().appendingPathComponent("switchboard-compat-v1.json")
        let fm = FileManager.default
        guard let binAttr = try? fm.attributesOfItem(atPath: binary.path),
              let recAttr = try? fm.attributesOfItem(atPath: receiptURL.path),
              let binSize = (binAttr[.size] as? NSNumber)?.int64Value,
              let binMod = (binAttr[.modificationDate] as? Date)?.timeIntervalSince1970,
              let recMod = (recAttr[.modificationDate] as? Date)?.timeIntervalSince1970 else { return nil }
        let key = CacheKey(binaryPath: binary.path, binarySize: binSize, binaryModified: binMod,
                           receiptPath: receiptURL.path, receiptModified: recMod)
        if let hit = cache.withLock({ $0[key] }) { return hit }
        let verified: String?
        if let data = try? Data(contentsOf: receiptURL),
           let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
           let contents = try? Data(contentsOf: binary, options: .alwaysMapped),
           SHA256.hash(data: contents).map({ String(format: "%02x", $0) }).joined() == receipt.sha256 {
            verified = receipt.version
        } else {
            verified = nil
        }
        cache.withLock { store in
            if store.count > 16 { store.removeAll(keepingCapacity: true) }
            store[key] = verified
        }
        return verified
    }
}
