// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// Foundation-only models, store-key mapping, engine-aware save-folder resolution,
// and 3-way sync verdict logic for Unifideck-compatible iroh P2P save sync.
// Compiled and tested directly on the host by tests/host/check-iroh-sync.py.

import Foundation

/// Identifies a game in the shared Unifideck iroh-docs namespace (`meta/<store>/<gameID>`).
/// Store names match domainus/unifideck's canonical `STORE_NAME` values 1:1.
struct IrohGameKey: Codable, Hashable, Sendable {
    var store: String
    var gameID: String

    var compositeKey: String { "\(store):\(gameID)" }

    static func resolve(
        steamAppID: Int? = nil,
        gogProductID: String? = nil,
        epicAppName: String? = nil,
        eaOfferID: String? = nil,
        itchGameID: Int? = nil,
        amazonProductID: String? = nil,
        xboxProductID: String? = nil,
        dlsiteWorkID: String? = nil,
        jastGameID: Int? = nil,
        dmmProductID: String? = nil,
        title: String
    ) -> IrohGameKey {
        if let id = steamAppID, id > 0 { return IrohGameKey(store: "steam", gameID: String(id)) }
        if let id = gogProductID, !id.isEmpty { return IrohGameKey(store: "gog", gameID: id) }
        if let id = epicAppName, !id.isEmpty { return IrohGameKey(store: "epic", gameID: id) }
        if let id = eaOfferID, !id.isEmpty { return IrohGameKey(store: "ea", gameID: id) }
        if let id = itchGameID, id > 0 { return IrohGameKey(store: "itch", gameID: String(id)) }
        if let id = amazonProductID, !id.isEmpty { return IrohGameKey(store: "amazon", gameID: id) }
        if let id = xboxProductID, !id.isEmpty { return IrohGameKey(store: "xbox", gameID: id) }
        if let id = dlsiteWorkID, !id.isEmpty { return IrohGameKey(store: "dlsite", gameID: id.uppercased()) }
        if let id = jastGameID, id > 0 { return IrohGameKey(store: "jastusa", gameID: String(id)) }
        if let id = dmmProductID, !id.isEmpty { return IrohGameKey(store: "dmm", gameID: id.lowercased()) }
        return IrohGameKey(store: "local", gameID: slug(title))
    }

    static func slug(_ title: String) -> String {
        let folded = title.lowercased().unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) { return Character(scalar) }
            return "-"
        }
        let collapsed = String(folded)
            .split(separator: "-", omittingEmptySubsequences: true)
            .joined(separator: "-")
        return collapsed.isEmpty ? "game" : String(collapsed.prefix(64))
    }
}

/// Resolved local save folder + optional filename globs for root-save engines (RGSS).
struct IrohSaveTarget: Equatable, Sendable {
    enum Source: String, Codable, Sendable {
        case manual
        case installSubdir
        case rgssRoot
        case renpy
        case prefixTitle
    }

    var saveDir: URL
    var includeGlobs: [String]
    var source: Source
}

/// Engine-aware save-folder resolution mirroring domainus/unifideck's `iroh_save_paths.py`.
enum IrohSaveResolver {
    /// RGSS (RPG Maker XP / VX / VX Ace) stores saves directly in the game root.
    /// Syncing only these globs matches Unifideck and avoids packing multi-hundred-MB assets.
    static let rgssSaveGlobs: [String] = [
        "Save*.rvdata2",
        "Save*.rvdata",
        "Save*.rxdata",
        "Global.rvdata2",
        "System.rvdata2",
    ]

    static let rgssArchiveSuffixes: [String] = [".rgss3a", ".rgss2a", ".rgssad"]

    static let dedicatedSaveSubdirs: [String] = [
        "www/save",
        "save",
        "Save",
        "Saves",
        "savedata",
        "SaveData",
        "UserData",
    ]

    private static let prefixSearchRoots: [String] = [
        "Saved Games",
        "Documents/My Games",
        "Documents",
        "AppData/Roaming",
        "AppData/LocalLow",
        "AppData/Local",
    ]

    private static let skippedPrefixFolders: Set<String> = [
        "microsoft", "windows", "temp", "tmp", "cache", "caches", "crashdumps",
        "logs", "webcache", "htmlcache", "steam", "madeira", "nvidia", "dxmt",
        "shadercache", "d3dscache", "packages", "programs", "renpy",
    ]

    static func normalizeTitle(_ title: String) -> String {
        String(title.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    /// Validates a user-entered path relative to `drive_c`, rejecting traversal or `drive_c` root.
    static func resolveManualPath(_ raw: String, driveC: URL) -> URL? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        if cleaned.lowercased().hasPrefix("c:/") {
            cleaned = String(cleaned.dropFirst(3))
        }
        while cleaned.hasPrefix("/") { cleaned.removeFirst() }
        guard !cleaned.isEmpty else { return nil }
        let parts = cleaned.split(separator: "/").map(String.init)
        guard !parts.isEmpty, !parts.contains(".."), !parts.contains(".") else { return nil }
        let root = driveC.standardizedFileURL
        let candidate = parts.reduce(root) { $0.appendingPathComponent($1, isDirectory: true) }.standardizedFileURL
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard candidate.path.hasPrefix(rootPath), candidate.path != root.path else { return nil }
        return candidate
    }

    static func isRGSSDirectory(_ dir: URL) -> Bool {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: dir.path) else { return false }
        for name in entries {
            let low = name.lowercased()
            if rgssArchiveSuffixes.contains(where: { low.hasSuffix($0) }) { return true }
            if low.hasPrefix("rgss") && low.hasSuffix(".dll") { return true }
        }
        let systemDir = dir.appendingPathComponent("System", isDirectory: true)
        if let sysEntries = try? fm.contentsOfDirectory(atPath: systemDir.path) {
            if sysEntries.contains(where: {
                let low = $0.lowercased()
                return low.hasPrefix("rgss") && low.hasSuffix(".dll")
            }) {
                return true
            }
        }
        return false
    }

    static func detectInInstallDir(_ dir: URL) -> IrohSaveTarget? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { return nil }
        for rel in dedicatedSaveSubdirs {
            let candidate = dir.appendingPathComponent(rel, isDirectory: true)
            var subIsDir: ObjCBool = false
            if fm.fileExists(atPath: candidate.path, isDirectory: &subIsDir), subIsDir.boolValue {
                return IrohSaveTarget(saveDir: candidate, includeGlobs: [], source: .installSubdir)
            }
        }
        if isRGSSDirectory(dir) {
            return IrohSaveTarget(saveDir: dir, includeGlobs: rgssSaveGlobs, source: .rgssRoot)
        }
        return nil
    }

    static func detectRenPySaveDir(driveC: URL, title: String) -> URL? {
        let norm = normalizeTitle(title)
        guard norm.count >= 3 else { return nil }
        let fm = FileManager.default
        let usersDir = driveC.appendingPathComponent("users", isDirectory: true)
        guard let users = try? fm.contentsOfDirectory(at: usersDir, includingPropertiesForKeys: nil) else { return nil }
        for user in users.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let renpyRoot = user.appendingPathComponent("AppData/Roaming/RenPy", isDirectory: true)
            guard let children = try? fm.contentsOfDirectory(at: renpyRoot, includingPropertiesForKeys: nil) else { continue }
            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: child.path, isDirectory: &isDir), isDir.boolValue else { continue }
                if child.lastPathComponent == "persistent" { continue }
                let cname = normalizeTitle(child.lastPathComponent)
                if !cname.isEmpty && (norm.contains(cname) || cname.contains(norm)) {
                    return child
                }
            }
        }
        return nil
    }

    static func detectPrefixSaveDirByTitle(driveC: URL, title: String) -> URL? {
        let norm = normalizeTitle(title)
        guard norm.count >= 3 else { return nil }
        let fm = FileManager.default
        let usersDir = driveC.appendingPathComponent("users", isDirectory: true)
        guard let users = try? fm.contentsOfDirectory(at: usersDir, includingPropertiesForKeys: nil) else { return nil }
        for user in users.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let uname = user.lastPathComponent.lowercased()
            if uname == "public" || uname == "default" { continue }
            for rel in prefixSearchRoots {
                let root = user.appendingPathComponent(rel, isDirectory: true)
                guard let children = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { continue }
                for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: child.path, isDirectory: &isDir), isDir.boolValue else { continue }
                    let rawName = child.lastPathComponent
                    if rawName.hasPrefix(".") || skippedPrefixFolders.contains(rawName.lowercased()) { continue }
                    let cname = normalizeTitle(rawName)
                    if cname.count >= 3 && (cname == norm || (norm.count >= 5 && norm.contains(cname)) || (norm.count >= 5 && cname.contains(norm))) {
                        return child
                    }
                    // Check one level deeper for Studio/Game folders (e.g. AppData/LocalLow/<Company>/<Game>)
                    if norm.count >= 5,
                       let grandChildren = try? fm.contentsOfDirectory(at: child, includingPropertiesForKeys: nil) {
                        for sub in grandChildren.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                            var subIsDir: ObjCBool = false
                            guard fm.fileExists(atPath: sub.path, isDirectory: &subIsDir), subIsDir.boolValue else { continue }
                            if normalizeTitle(sub.lastPathComponent) == norm {
                                return sub
                            }
                        }
                    }
                }
            }
        }
        return nil
    }

    static func resolve(
        installDir: URL?,
        driveC: URL,
        title: String,
        manualRelativePath: String? = nil
    ) -> IrohSaveTarget? {
        if let manualRelativePath, let manual = resolveManualPath(manualRelativePath, driveC: driveC) {
            return IrohSaveTarget(saveDir: manual, includeGlobs: [], source: .manual)
        }
        if let installDir {
            if let hit = detectInInstallDir(installDir) { return hit }
            // Some games place the executable in a subfolder (e.g. Game/bin/Game.exe).
            let parent = installDir.deletingLastPathComponent()
            let driveRoot = driveC.standardizedFileURL.path
            if parent.standardizedFileURL.path.hasPrefix(driveRoot + "/") && parent.standardizedFileURL.path != driveRoot {
                if let hit = detectInInstallDir(parent) { return hit }
            }
        }
        if let renpy = detectRenPySaveDir(driveC: driveC, title: title) {
            return IrohSaveTarget(saveDir: renpy, includeGlobs: [], source: .renpy)
        }
        if let prefixMatch = detectPrefixSaveDirByTitle(driveC: driveC, title: title) {
            return IrohSaveTarget(saveDir: prefixMatch, includeGlobs: [], source: .prefixTitle)
        }
        return nil
    }

    /// Formats a `URL` inside `drive_c` as a Windows-style relative path (`C:\...`) for display.
    static func displayPath(_ url: URL, driveC: URL) -> String {
        let root = driveC.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        if path.hasPrefix(root + "/") {
            let rel = String(path.dropFirst(root.count + 1)).replacingOccurrences(of: "/", with: "\\")
            return "C:\\" + rel
        }
        return path
    }
}

/// 3-way sync verdict comparing local fingerprint, remote manifest fingerprint, and last-synced baseline.
enum IrohSyncVerdict: String, Codable, Equatable, Sendable {
    case empty
    case inSync
    case localOnly
    case remoteOnly
    case localNewer
    case remoteNewer
    case conflict

    var label: String {
        switch self {
        case .empty: return "No saves yet"
        case .inSync: return "Up to date"
        case .localOnly: return "Only on this device"
        case .remoteOnly: return "Available from peer"
        case .localNewer: return "Newer on this device"
        case .remoteNewer: return "Newer on peer"
        case .conflict: return "Changed on both devices"
        }
    }

    static func decide(localHash: String?, remoteHash: String?, baselineHash: String?) -> IrohSyncVerdict {
        switch (localHash, remoteHash) {
        case (nil, nil):
            return .empty
        case (.some, nil):
            return .localOnly
        case (nil, .some):
            return .remoteOnly
        case let (.some(local), .some(remote)):
            if local == remote { return .inSync }
            if let base = baselineHash {
                if local == base && remote != base { return .remoteNewer }
                if remote == base && local != base { return .localNewer }
            }
            return .conflict
        }
    }
}

/// Persisted last-synced baseline per `store:gameID`.
struct IrohSyncBaseline: Codable, Equatable, Sendable {
    var contentSHA256: String
    var archiveHash: String?
    var syncedAt: Date
}

// MARK: - Wire JSON models matching build/iroh-sync-ios & domainus/unifideck

struct IrohNodeStatus: Codable, Equatable, Sendable {
    var running: Bool
    var mode: String
    var nodeID: String
    var paired: Bool
    var docID: String?
    var ticket: String?
    var peersConnected: Int
    var peerIDs: [String]
    var savedGamesCount: Int

    enum CodingKeys: String, CodingKey {
        case running, mode, paired, ticket
        case nodeID = "node_id"
        case docID = "doc_id"
        case peersConnected = "peers_connected"
        case peerIDs = "peer_ids"
        case savedGamesCount = "saved_games_count"
    }
}

struct IrohDiscoveredPeer: Codable, Identifiable, Equatable, Sendable {
    var name: String
    var host: String
    var pairPort: UInt16
    var mode: String
    var nodeID: String
    var pinActive: Bool

    var id: String { nodeID }

    enum CodingKeys: String, CodingKey {
        case name, host, mode
        case pairPort = "pair_port"
        case nodeID = "node_id"
        case pinActive = "pin_active"
    }
}

struct IrohPinSession: Codable, Equatable, Sendable {
    var active: Bool
    var pin: String
    var port: UInt16
    var hosts: [String]
    var expiresInS: UInt64

    enum CodingKeys: String, CodingKey {
        case active, pin, port, hosts
        case expiresInS = "expires_in_s"
    }
}

struct IrohSaveManifest: Codable, Identifiable, Equatable, Sendable {
    var version: UInt32
    var store: String
    var gameID: String
    var deviceID: String
    var updatedAt: Double
    var fileCount: Int
    var totalBytes: UInt64
    var archiveHash: String
    var archiveSize: UInt64
    var contentSHA256: String

    var id: String { "\(archiveHash)-\(Int64(updatedAt * 1000))" }
    var date: Date { Date(timeIntervalSince1970: updatedAt) }

    enum CodingKeys: String, CodingKey {
        case version, store
        case gameID = "game_id"
        case deviceID = "device_id"
        case updatedAt = "updated_at"
        case fileCount = "file_count"
        case totalBytes = "total_bytes"
        case archiveHash = "archive_hash"
        case archiveSize = "archive_size"
        case contentSHA256 = "content_sha256"
    }
}

struct IrohSaveInfo: Codable, Equatable, Sendable {
    var hasSaves: Bool
    var timestamp: Double
    var fileCount: Int
    var totalBytes: UInt64
    var deviceID: String?
    var archiveHash: String?
    var contentSHA256: String?

    var date: Date? { hasSaves && timestamp > 0 ? Date(timeIntervalSince1970: timestamp) : nil }

    enum CodingKeys: String, CodingKey {
        case timestamp
        case hasSaves = "has_saves"
        case fileCount = "file_count"
        case totalBytes = "total_bytes"
        case deviceID = "device_id"
        case archiveHash = "archive_hash"
        case contentSHA256 = "content_sha256"
    }
}

struct IrohPushResult: Codable, Equatable, Sendable {
    var ok: Bool
    var manifest: IrohSaveManifest
}

struct IrohPullResult: Codable, Equatable, Sendable {
    var ok: Bool
    var extractedFiles: Int
    var manifest: IrohSaveManifest?

    enum CodingKeys: String, CodingKey {
        case ok, manifest
        case extractedFiles = "extracted_files"
    }
}

struct IrohGcReport: Codable, Equatable, Sendable {
    var ok: Bool
    var prunedHistoryKeys: Int
    var prunedTags: Int
    var retainedGames: Int

    enum CodingKeys: String, CodingKey {
        case ok
        case prunedHistoryKeys = "pruned_history_keys"
        case prunedTags = "pruned_tags"
        case retainedGames = "retained_games"
    }
}

struct IrohLocalFingerprint: Codable, Equatable, Sendable {
    var hasFiles: Bool
    var fileCount: Int
    var totalBytes: UInt64
    var latestMtime: Double
    var contentSHA256: String?

    var date: Date? { hasFiles && latestMtime > 0 ? Date(timeIntervalSince1970: latestMtime) : nil }

    enum CodingKeys: String, CodingKey {
        case hasFiles = "has_files"
        case fileCount = "file_count"
        case totalBytes = "total_bytes"
        case latestMtime = "latest_mtime"
        case contentSHA256 = "content_sha256"
    }
}
