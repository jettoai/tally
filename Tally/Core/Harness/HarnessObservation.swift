import Foundation
import CryptoKit
import Darwin

enum HarnessObservation {
    static func refreshSkill(_ entries: inout [String: String], path: String,
                             oldHashes: Set<String>, newHash: String) {
        for key in Array(entries.keys) where HarnessIO.canonical(key) == path {
            guard let value = entries[key], let mode = value.range(of: ":mode=", options: .backwards) else { continue }
            let prefix = String(value[..<mode.lowerBound])
            let oldHash = String(prefix.suffix(64))
            guard oldHashes.contains(oldHash), prefix == oldHash || prefix.hasSuffix(":" + oldHash) else { continue }
            // Keep the recorded link and mode so unrelated drift cannot become the new baseline.
            entries[key] = String(prefix.dropLast(64)) + newHash + value[mode.lowerBound...]
        }
    }

    static func capture(_ location: HarnessLocation, fileLimit: Int = 268_435_456,
                        totalLimit: Int = 2_147_483_648) throws -> [String: String] {
        var entries: [String: String] = [:], bytes = 0
        let roots = location.sourceConfigs + [location.targetConfig, location.sourceInstructions,
            location.targetInstructions, location.targetSkills]
            + ["hooks", "scripts", "skills", "rules", "agents"].map { location.sourceRoot + "/" + $0 }
        func digest(_ path: String) throws -> String {
            let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { throw HarnessError("Cannot read inventory file: \(path)") }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
                throw HarnessError("Not a readable regular file: \(path)")
            }
            guard info.st_size <= fileLimit, info.st_size <= totalLimit - bytes else {
                throw HarnessError("Harness inventory exceeded its byte limit.")
            }
            var hash = SHA256(), count = 0
            while let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty {
                count += chunk.count
                guard count <= fileLimit, chunk.count <= totalLimit - bytes else {
                    throw HarnessError("Harness inventory exceeded its byte limit.")
                }
                bytes += chunk.count
                hash.update(data: chunk)
            }
            return hash.finalize().map { String(format: "%02x", $0) }.joined()
                + ":mode=" + String(info.st_mode & 0o7777)
        }
        func visit(_ path: String) throws {
            guard entries.count < 20_000 else { throw HarnessError("Harness inventory exceeded its size limit.") }
            if let link = try? FileManager.default.destinationOfSymbolicLink(atPath: path) {
                // Directory links are observed, not recursively followed into arbitrary trees.
                entries[path] = "link:" + link + ":" + HarnessIO.canonical(path)
                let resolved = HarnessIO.canonical(path)
                if (try? URL(fileURLWithPath: resolved).resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                   HarnessIO.exists(resolved) {
                    entries[path] = entries[path]! + ":" + (try digest(resolved))
                }
                return
            }
            guard HarnessIO.exists(path) else { entries[path] = "missing"; return }
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            if attributes[.type] as? FileAttributeType == .typeDirectory {
                entries[path] = "directory"
                for name in try FileManager.default.contentsOfDirectory(atPath: path).sorted()
                    where ![".git", "__pycache__", "node_modules", ".venv", ".DS_Store"].contains(name) {
                    try visit(path + "/" + name)
                }
            } else {
                entries[path] = try digest(path)
            }
        }
        for root in Set(roots).sorted() { try visit(root) }
        return entries
    }

    static func changes(_ manifest: HarnessManifest) throws -> [String] {
        let current = try capture(manifest.location)
        return Set(current.keys).union(manifest.observations.keys).sorted().filter {
            current[$0] != manifest.observations[$0]
        }
    }
}
