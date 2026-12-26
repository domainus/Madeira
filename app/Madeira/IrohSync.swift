// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// Runtime manager & C-FFI actor for Unifideck-compatible iroh P2P save sync.
// Links against libmadeira_iroh.a (build/iroh-sync-ios, MadeiraIroh.h).

import Foundation
import SwiftUI
import UIKit

enum IrohSyncError: LocalizedError {
    case disabled
    case notStarted
    case notPaired
    case noSaveFolder
    case native(String)
    case decode(String)

    var errorDescription: String? {
        switch self {
        case .disabled: return "Peer-to-peer save sync is turned off."
        case .notStarted: return "The iroh sync node is not running yet."
        case .notPaired: return "Pair Madeira with Unifideck or create a sync group first."
        case .noSaveFolder: return "Could not locate this game's save folder. Set a custom save folder in Game details."
        case .native(let msg): return msg
        case .decode(let what): return "Could not decode iroh response (\(what))."
        }
    }
}

/// Settings › Saves and backups › Peer-to-peer save sync (iroh).
@MainActor final class IrohSyncSetting: ObservableObject {
    static let shared = IrohSyncSetting()

    private static let deviceNameKey = "madeira.iroh.deviceName"

    @Published var on = MadeiraConfig.flag("MADEIRA_IROH_SYNC", fallback: false) {
        didSet {
            guard on != oldValue else { return }
            MadeiraConfig.set("env.MADEIRA_IROH_SYNC", on ? "1" : "0")
            LogStore.shared.log("[iroh-sync] setting on=\(on ? 1 : 0)")
            Task { await IrohSync.shared.applyEnabledState(on) }
        }
    }

    @Published var autoPull = MadeiraConfig.flag("MADEIRA_IROH_AUTO_PULL", fallback: true) {
        didSet {
            guard autoPull != oldValue else { return }
            MadeiraConfig.set("env.MADEIRA_IROH_AUTO_PULL", autoPull ? nil : "0")
            LogStore.shared.log("[iroh-sync] setting auto-pull=\(autoPull ? 1 : 0)")
        }
    }

    @Published var autoPush = MadeiraConfig.flag("MADEIRA_IROH_AUTO_PUSH", fallback: false) {
        didSet {
            guard autoPush != oldValue else { return }
            MadeiraConfig.set("env.MADEIRA_IROH_AUTO_PUSH", autoPush ? "1" : nil)
            LogStore.shared.log("[iroh-sync] setting auto-push=\(autoPush ? 1 : 0)")
        }
    }

    @Published var deviceName: String = {
        let saved = UserDefaults.standard.string(forKey: IrohSyncSetting.deviceNameKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let saved, !saved.isEmpty { return saved }
        let name = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Madeira" : name
    }() {
        didSet {
            let trimmed = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
            UserDefaults.standard.set(trimmed.isEmpty ? "Madeira" : trimmed, forKey: Self.deviceNameKey)
        }
    }
}

/// Serializes all C-FFI calls to libmadeira_iroh.a off the main thread.
private final class IrohNativeClient: @unchecked Sendable {
    private let queue = DispatchQueue(label: "madeira.iroh.ffi", qos: .userInitiated)
    private var handle: OpaquePointer?

    private func takeString(_ ptr: UnsafeMutablePointer<CChar>?) -> String? {
        guard let ptr else { return nil }
        defer { madeira_iroh_string_free(ptr) }
        return String(cString: ptr)
    }

    private func decode<T: Decodable>(_ type: T.Type, json: String?, context: String) throws -> T {
        guard let json, let data = json.data(using: .utf8) else {
            throw IrohSyncError.decode(context)
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw IrohSyncError.decode("\(context): \(error.localizedDescription)")
        }
    }

    private func run<T: Sendable>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                do { cont.resume(returning: try work()) }
                catch { cont.resume(throwing: error) }
            }
        }
    }

    func start(dataDir: URL, deviceName: String) async throws -> IrohNodeStatus {
        try await run {
            if self.handle == nil {
                try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
                var errPtr: UnsafeMutablePointer<CChar>?
                let h = dataDir.path.withCString { dirC in
                    deviceName.withCString { nameC in
                        madeira_iroh_start(dirC, nameC, &errPtr)
                    }
                }
                guard let h else {
                    throw IrohSyncError.native(self.takeString(errPtr) ?? "Failed to start iroh node.")
                }
                self.handle = h
            }
            return try self.statusSync()
        }
    }

    func stop() async {
        _ = try? await run {
            if let h = self.handle {
                madeira_iroh_stop(h)
                self.handle = nil
            }
        }
    }

    private func requireHandle() throws -> OpaquePointer {
        guard let h = handle else { throw IrohSyncError.notStarted }
        return h
    }

    private func statusSync() throws -> IrohNodeStatus {
        let h = try requireHandle()
        var outPtr: UnsafeMutablePointer<CChar>?
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc = madeira_iroh_status(h, &outPtr, &errPtr)
        guard rc == 0 else { throw IrohSyncError.native(takeString(errPtr) ?? "status failed") }
        return try decode(IrohNodeStatus.self, json: takeString(outPtr), context: "status")
    }

    func status() async throws -> IrohNodeStatus {
        try await run { try self.statusSync() }
    }

    func createPairing() async throws -> (docID: String, ticket: String) {
        struct Reply: Decodable { let doc_id: String; let ticket: String }
        return try await run {
            let h = try self.requireHandle()
            var outPtr: UnsafeMutablePointer<CChar>?
            var errPtr: UnsafeMutablePointer<CChar>?
            let rc = madeira_iroh_create_pairing(h, &outPtr, &errPtr)
            guard rc == 0 else { throw IrohSyncError.native(self.takeString(errPtr) ?? "create pairing failed") }
            let r = try self.decode(Reply.self, json: self.takeString(outPtr), context: "create-pairing")
            return (r.doc_id, r.ticket)
        }
    }

    func joinPairing(ticket: String) async throws -> String {
        struct Reply: Decodable { let doc_id: String }
        return try await run {
            let h = try self.requireHandle()
            var outPtr: UnsafeMutablePointer<CChar>?
            var errPtr: UnsafeMutablePointer<CChar>?
            let rc = ticket.withCString { t in madeira_iroh_join_pairing(h, t, &outPtr, &errPtr) }
            guard rc == 0 else { throw IrohSyncError.native(self.takeString(errPtr) ?? "join pairing failed") }
            return try self.decode(Reply.self, json: self.takeString(outPtr), context: "join-pairing").doc_id
        }
    }

    func leavePairing() async throws {
        try await run {
            let h = try self.requireHandle()
            var errPtr: UnsafeMutablePointer<CChar>?
            let rc = madeira_iroh_leave_pairing(h, &errPtr)
            guard rc == 0 else { throw IrohSyncError.native(self.takeString(errPtr) ?? "leave pairing failed") }
        }
    }

    func discoverPeers() async throws -> [IrohDiscoveredPeer] {
        struct Reply: Decodable { let peers: [IrohDiscoveredPeer] }
        return try await run {
            let h = try self.requireHandle()
            var outPtr: UnsafeMutablePointer<CChar>?
            var errPtr: UnsafeMutablePointer<CChar>?
            let rc = madeira_iroh_discover_peers(h, &outPtr, &errPtr)
            guard rc == 0 else { throw IrohSyncError.native(self.takeString(errPtr) ?? "discover peers failed") }
            return try self.decode(Reply.self, json: self.takeString(outPtr), context: "discover").peers
        }
    }

    func openPinPairing(ttlSeconds: UInt32 = 180) async throws -> IrohPinSession {
        struct Reply: Decodable { let session: IrohPinSession }
        return try await run {
            let h = try self.requireHandle()
            var outPtr: UnsafeMutablePointer<CChar>?
            var errPtr: UnsafeMutablePointer<CChar>?
            let rc = madeira_iroh_open_pin_pairing(h, ttlSeconds, &outPtr, &errPtr)
            guard rc == 0 else { throw IrohSyncError.native(self.takeString(errPtr) ?? "open PIN pairing failed") }
            return try self.decode(Reply.self, json: self.takeString(outPtr), context: "open-pin").session
        }
    }

    func closePinPairing() async {
        _ = try? await run {
            if let h = self.handle { madeira_iroh_close_pin_pairing(h) }
        }
    }

    func joinPin(host: String, port: UInt16, pin: String) async throws -> String {
        struct Reply: Decodable { let doc_id: String }
        return try await run {
            let h = try self.requireHandle()
            var outPtr: UnsafeMutablePointer<CChar>?
            var errPtr: UnsafeMutablePointer<CChar>?
            let rc = host.withCString { hostC in
                pin.withCString { pinC in
                    madeira_iroh_join_pin(h, hostC, port, pinC, &outPtr, &errPtr)
                }
            }
            guard rc == 0 else { throw IrohSyncError.native(self.takeString(errPtr) ?? "PIN pairing failed") }
            return try self.decode(Reply.self, json: self.takeString(outPtr), context: "join-pin").doc_id
        }
    }

    func getSaveInfo(store: String, gameID: String) async throws -> IrohSaveInfo {
        try await run {
            let h = try self.requireHandle()
            var outPtr: UnsafeMutablePointer<CChar>?
            var errPtr: UnsafeMutablePointer<CChar>?
            let rc = store.withCString { sC in
                gameID.withCString { gC in
                    madeira_iroh_get_save_info(h, sC, gC, &outPtr, &errPtr)
                }
            }
            guard rc == 0 else { throw IrohSyncError.native(self.takeString(errPtr) ?? "get save info failed") }
            return try self.decode(IrohSaveInfo.self, json: self.takeString(outPtr), context: "save-info")
        }
    }

    func pushSave(store: String, gameID: String, localDir: URL, deviceID: String, globs: [String]) async throws -> IrohPushResult {
        let globsJSON = (try? String(data: JSONEncoder().encode(globs), encoding: .utf8)) ?? "[]"
        return try await run {
            let h = try self.requireHandle()
            var outPtr: UnsafeMutablePointer<CChar>?
            var errPtr: UnsafeMutablePointer<CChar>?
            let rc = store.withCString { sC in
                gameID.withCString { gC in
                    localDir.path.withCString { dirC in
                        deviceID.withCString { devC in
                            globsJSON.withCString { globsC in
                                madeira_iroh_push_save(h, sC, gC, dirC, devC, globsC, &outPtr, &errPtr)
                            }
                        }
                    }
                }
            }
            guard rc == 0 else { throw IrohSyncError.native(self.takeString(errPtr) ?? "push save failed") }
            return try self.decode(IrohPushResult.self, json: self.takeString(outPtr), context: "push-save")
        }
    }

    func pullSave(store: String, gameID: String, localDir: URL) async throws -> IrohPullResult {
        try await run {
            let h = try self.requireHandle()
            var outPtr: UnsafeMutablePointer<CChar>?
            var errPtr: UnsafeMutablePointer<CChar>?
            let rc = store.withCString { sC in
                gameID.withCString { gC in
                    localDir.path.withCString { dirC in
                        madeira_iroh_pull_save(h, sC, gC, dirC, &outPtr, &errPtr)
                    }
                }
            }
            guard rc == 0 else { throw IrohSyncError.native(self.takeString(errPtr) ?? "pull save failed") }
            return try self.decode(IrohPullResult.self, json: self.takeString(outPtr), context: "pull-save")
        }
    }

    func listHistory(store: String, gameID: String) async throws -> [IrohSaveManifest] {
        struct Reply: Decodable { let versions: [IrohSaveManifest] }
        return try await run {
            let h = try self.requireHandle()
            var outPtr: UnsafeMutablePointer<CChar>?
            var errPtr: UnsafeMutablePointer<CChar>?
            let rc = store.withCString { sC in
                gameID.withCString { gC in
                    madeira_iroh_list_history(h, sC, gC, &outPtr, &errPtr)
                }
            }
            guard rc == 0 else { throw IrohSyncError.native(self.takeString(errPtr) ?? "list history failed") }
            return try self.decode(Reply.self, json: self.takeString(outPtr), context: "history").versions
        }
    }

    func restoreSave(store: String, gameID: String, archiveHash: String, localDir: URL) async throws -> IrohPullResult {
        try await run {
            let h = try self.requireHandle()
            var outPtr: UnsafeMutablePointer<CChar>?
            var errPtr: UnsafeMutablePointer<CChar>?
            let rc = store.withCString { sC in
                gameID.withCString { gC in
                    archiveHash.withCString { hashC in
                        localDir.path.withCString { dirC in
                            madeira_iroh_restore_save(h, sC, gC, hashC, dirC, &outPtr, &errPtr)
                        }
                    }
                }
            }
            guard rc == 0 else { throw IrohSyncError.native(self.takeString(errPtr) ?? "restore save failed") }
            return try self.decode(IrohPullResult.self, json: self.takeString(outPtr), context: "restore-save")
        }
    }

    func runGC() async throws -> IrohGcReport {
        try await run {
            let h = try self.requireHandle()
            var outPtr: UnsafeMutablePointer<CChar>?
            var errPtr: UnsafeMutablePointer<CChar>?
            let rc = madeira_iroh_run_gc(h, &outPtr, &errPtr)
            guard rc == 0 else { throw IrohSyncError.native(self.takeString(errPtr) ?? "GC failed") }
            return try self.decode(IrohGcReport.self, json: self.takeString(outPtr), context: "gc")
        }
    }

    func fingerprintDir(localDir: URL, globs: [String]) async throws -> IrohLocalFingerprint {
        let globsJSON = (try? String(data: JSONEncoder().encode(globs), encoding: .utf8)) ?? "[]"
        return try await run {
            var outPtr: UnsafeMutablePointer<CChar>?
            var errPtr: UnsafeMutablePointer<CChar>?
            let rc = localDir.path.withCString { dirC in
                globsJSON.withCString { globsC in
                    madeira_iroh_fingerprint_dir(dirC, globsC, &outPtr, &errPtr)
                }
            }
            guard rc == 0 else { throw IrohSyncError.native(self.takeString(errPtr) ?? "fingerprint failed") }
            return try self.decode(IrohLocalFingerprint.self, json: self.takeString(outPtr), context: "fingerprint")
        }
    }
}

@MainActor final class IrohSync: ObservableObject {
    static let shared = IrohSync()

    enum Phase: Equatable {
        case idle, checking, pulling, pushing, ready
        case failed(String)
    }

    struct GameState: Equatable {
        var phase: Phase = .idle
        var target: IrohSaveTarget?
        var verdict: IrohSyncVerdict?
        var local: IrohLocalFingerprint?
        var remote: IrohSaveInfo?
        var note: String?
    }

    struct ActivityItem: Identifiable, Equatable {
        let id = UUID()
        let title: String
        let compositeKey: String
        let detail: String
        let verdict: IrohSyncVerdict?
        let date: Date
    }

    @Published private(set) var status: IrohNodeStatus?
    @Published private(set) var discoveredPeers: [IrohDiscoveredPeer] = []
    @Published private(set) var pinSession: IrohPinSession?
    @Published private(set) var pinExpiresAt: Date?
    @Published private(set) var discovering = false
    @Published private(set) var busyNode = false
    @Published private(set) var syncingAll = false
    @Published private(set) var lastSyncSummary: String?
    @Published private(set) var recentActivity: [ActivityItem] = []
    @Published private(set) var gameStates: [String: GameState] = [:]
    @Published var error: String?

    private let client = IrohNativeClient()
    private var busyGames = Set<String>()
    private var started = false
    private var overrides: [String: String] = [:]
    private var baselines: [String: IrohSyncBaseline] = [:]

    var isBusy: Bool { !busyGames.isEmpty }
    var isPaired: Bool { status?.paired == true }

    private static var supportDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Madeira", isDirectory: true)
    }
    private static var dataDir: URL { supportDir.appendingPathComponent("iroh", isDirectory: true) }
    private static var overridesURL: URL { supportDir.appendingPathComponent("iroh-save-overrides.json") }
    private static var baselinesURL: URL { supportDir.appendingPathComponent("iroh-sync-baselines.json") }

    /// Local safety backups written before any pull/restore overwrites files (visible in Files app).
    static var backupsFolder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Iroh Save Backups", isDirectory: true)
    }

    private init() {
        if let data = try? Data(contentsOf: Self.overridesURL),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            overrides = decoded
        }
        if let data = try? Data(contentsOf: Self.baselinesURL),
           let decoded = try? JSONDecoder().decode([String: IrohSyncBaseline].self, from: data) {
            baselines = decoded
        }
    }

    private func persistOverrides() {
        try? FileManager.default.createDirectory(at: Self.supportDir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(overrides) {
            try? data.write(to: Self.overridesURL, options: .atomic)
        }
    }

    private func persistBaselines() {
        try? FileManager.default.createDirectory(at: Self.supportDir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(baselines) {
            try? data.write(to: Self.baselinesURL, options: .atomic)
        }
    }

    private func log(_ msg: String) { LogStore.shared.log("[iroh-sync] " + msg) }

    private func recordActivity(title: String, key: String, detail: String, verdict: IrohSyncVerdict?) {
        let item = ActivityItem(title: title, compositeKey: key, detail: detail, verdict: verdict, date: Date())
        recentActivity.removeAll { $0.compositeKey == key }
        recentActivity.insert(item, at: 0)
        if recentActivity.count > 12 { recentActivity = Array(recentActivity.prefix(12)) }
    }

    // MARK: Lifecycle

    func start() {
        guard !started else { return }
        started = true
        if IrohSyncSetting.shared.on {
            Task { await ensureStarted() }
        }
    }

    func applyEnabledState(_ enabled: Bool) async {
        if enabled {
            await ensureStarted()
        } else {
            pinSession = nil
            pinExpiresAt = nil
            discoveredPeers = []
            await client.stop()
            status = nil
            log("stopped")
        }
    }

    @discardableResult
    func ensureStarted() async -> Bool {
        guard IrohSyncSetting.shared.on else { return false }
        if status?.running == true { return true }
        busyNode = true
        defer { busyNode = false }
        do {
            let st = try await client.start(dataDir: Self.dataDir, deviceName: IrohSyncSetting.shared.deviceName)
            status = st
            error = nil
            log("started node=\(st.nodeID.prefix(12)) paired=\(st.paired ? 1 : 0) peers=\(st.peersConnected)")
            return true
        } catch {
            self.error = error.localizedDescription
            log("start failed: \(error.localizedDescription)")
            return false
        }
    }

    func refreshStatus() async {
        guard await ensureStarted() else { return }
        do {
            status = try await client.status()
        } catch {
            self.error = error.localizedDescription
        }
    }

    // MARK: Pairing

    @discardableResult
    func createSyncGroup() async -> Bool {
        guard await ensureStarted() else { return false }
        busyNode = true; defer { busyNode = false }
        do {
            let created = try await client.createPairing()
            status = try await client.status()
            error = nil
            log("created sync group doc=\(created.docID.prefix(12))")
            return true
        } catch {
            self.error = error.localizedDescription
            log("create group failed: \(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    func joinSyncGroup(ticket: String) async -> Bool {
        let trimmed = ticket.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard await ensureStarted() else { return false }
        busyNode = true; defer { busyNode = false }
        do {
            let docID = try await client.joinPairing(ticket: trimmed)
            status = try await client.status()
            error = nil
            log("joined sync group doc=\(docID.prefix(12))")
            return true
        } catch {
            self.error = error.localizedDescription
            log("join ticket failed: \(error.localizedDescription)")
            return false
        }
    }

    func leaveSyncGroup() async {
        guard status?.running == true else { return }
        busyNode = true; defer { busyNode = false }
        do {
            await client.closePinPairing()
            pinSession = nil
            pinExpiresAt = nil
            try await client.leavePairing()
            status = try await client.status()
            gameStates = [:]
            recentActivity = []
            lastSyncSummary = nil
            error = nil
            log("left sync group")
        } catch {
            self.error = error.localizedDescription
        }
    }

    func discoverLANPeers() async {
        guard await ensureStarted() else { return }
        discovering = true; defer { discovering = false }
        do {
            discoveredPeers = try await client.discoverPeers()
            error = nil
            log("discovered \(discoveredPeers.count) LAN peer(s)")
        } catch {
            self.error = error.localizedDescription
        }
    }

    func openPinPairing() async {
        guard await ensureStarted() else { return }
        busyNode = true; defer { busyNode = false }
        do {
            let session = try await client.openPinPairing(ttlSeconds: 180)
            pinSession = session
            pinExpiresAt = session.expiresInS > 0 ? Date().addingTimeInterval(TimeInterval(session.expiresInS)) : nil
            error = nil
            log("opened PIN pairing port=\(session.port)")
        } catch {
            self.error = error.localizedDescription
        }
    }

    func closePinPairing() async {
        await client.closePinPairing()
        pinSession = nil
        pinExpiresAt = nil
    }

    @discardableResult
    func joinViaPIN(host: String, port: UInt16, pin: String) async -> Bool {
        guard await ensureStarted() else { return false }
        busyNode = true; defer { busyNode = false }
        do {
            let docID = try await client.joinPin(host: host, port: port, pin: pin)
            status = try await client.status()
            error = nil
            log("paired via PIN host=\(host) doc=\(docID.prefix(12))")
            return true
        } catch {
            self.error = error.localizedDescription
            log("PIN pairing failed: \(error.localizedDescription)")
            return false
        }
    }

    /// Checks and syncs all installed games that have a resolved save folder.
    /// Pulls strictly newer peer saves when auto-pull is on and pushes strictly newer local saves
    /// when auto-push is on; conflicts are reported without overwriting.
    func syncNow() async {
        guard !syncingAll else { return }
        guard await ensureStarted(), isPaired else { return }
        syncingAll = true
        defer { syncingAll = false }
        await refreshStatus()
        let entries = NewLookGames.shared.all.map(\.entry).filter { $0.desktop != true }
        var checked = 0, pulled = 0, pushed = 0, conflicts = 0
        for entry in entries {
            guard resolveTarget(for: entry) != nil else { continue }
            await check(entry: entry)
            checked += 1
            let verdict = state(for: entry).verdict
            switch verdict {
            case .remoteOnly, .remoteNewer:
                if IrohSyncSetting.shared.autoPull, await pull(entry: entry) { pulled += 1 }
            case .localOnly, .localNewer:
                if IrohSyncSetting.shared.autoPush, await push(entry: entry) { pushed += 1 }
            case .conflict:
                conflicts += 1
            default:
                break
            }
        }
        await refreshStatus()
        if checked == 0 {
            lastSyncSummary = "Status refreshed · no detected game save folders yet."
        } else {
            var parts = ["Checked \(checked) game\(checked == 1 ? "" : "s")"]
            if pulled > 0 { parts.append("pulled \(pulled)") }
            if pushed > 0 { parts.append("pushed \(pushed)") }
            if conflicts > 0 { parts.append("\(conflicts) conflict\(conflicts == 1 ? "" : "s")") }
            if pulled == 0 && pushed == 0 && conflicts == 0 { parts.append("all up to date") }
            lastSyncSummary = parts.joined(separator: " · ")
        }
    }

    func runGC() async -> IrohGcReport? {
        guard await ensureStarted() else { return nil }
        busyNode = true; defer { busyNode = false }
        do {
            let report = try await client.runGC()
            status = try await client.status()
            log("gc pruned_history=\(report.prunedHistoryKeys) pruned_tags=\(report.prunedTags) games=\(report.retainedGames)")
            return report
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    // MARK: Per-game mapping & save folder resolution

    static func gameKey(for entry: LibraryEntry) -> IrohGameKey {
        IrohGameKey.resolve(
            steamAppID: entry.steamAppID,
            gogProductID: entry.gogProductID,
            epicAppName: entry.epicAppName,
            eaOfferID: entry.eaOfferID,
            itchGameID: entry.itchGameID,
            amazonProductID: entry.amazonProductID,
            xboxProductID: entry.xboxProductID,
            dlsiteWorkID: entry.dlsiteWorkID,
            jastGameID: entry.jastGameID,
            dmmProductID: entry.dmmProductID,
            title: entry.title
        )
    }

    func manualPath(for entry: LibraryEntry) -> String {
        overrides[Self.gameKey(for: entry).compositeKey] ?? ""
    }

    func setManualPath(_ raw: String, for entry: LibraryEntry) {
        let key = Self.gameKey(for: entry).compositeKey
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            overrides.removeValue(forKey: key)
        } else {
            overrides[key] = trimmed
        }
        persistOverrides()
        let resolved = resolveTarget(for: entry)
        var s = gameStates[key] ?? GameState()
        s.target = resolved
        gameStates[key] = s
    }

    func resolveTarget(for entry: LibraryEntry) -> IrohSaveTarget? {
        let key = Self.gameKey(for: entry).compositeKey
        let drive = LibraryModel.drive
        let installDir: URL? = entry.desktop == true ? nil
            : drive.appendingPathComponent(entry.relativePath).deletingLastPathComponent()
        return IrohSaveResolver.resolve(
            installDir: installDir,
            driveC: drive,
            title: entry.title,
            manualRelativePath: overrides[key]
        )
    }

    func state(for entry: LibraryEntry) -> GameState {
        let key = Self.gameKey(for: entry).compositeKey
        var s = gameStates[key] ?? GameState()
        if s.target == nil { s.target = resolveTarget(for: entry) }
        return s
    }

    private func updateGame(_ key: String, _ change: (inout GameState) -> Void) {
        var s = gameStates[key] ?? GameState()
        change(&s)
        gameStates[key] = s
    }

    private func backupLocalSaves(target: IrohSaveTarget, key: IrohGameKey) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: target.saveDir.path) else { return }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let folderName = "\(key.store)-\(key.gameID)".replacingOccurrences(of: "/", with: "-")
        let dest = Self.backupsFolder.appendingPathComponent(folderName, isDirectory: true)
            .appendingPathComponent(stamp, isDirectory: true)
        do {
            try fm.createDirectory(at: dest, withIntermediateDirectories: true)
            if target.includeGlobs.isEmpty {
                let items = try fm.contentsOfDirectory(at: target.saveDir, includingPropertiesForKeys: nil)
                for item in items where item.lastPathComponent != ".unifideck_sync.json" {
                    let targetItem = dest.appendingPathComponent(item.lastPathComponent)
                    try? fm.copyItem(at: item, to: targetItem)
                }
            } else {
                let items = try fm.contentsOfDirectory(at: target.saveDir, includingPropertiesForKeys: nil)
                for item in items {
                    let name = item.lastPathComponent
                    if target.includeGlobs.contains(where: { Self.simpleGlobMatch(pattern: $0, text: name) }) {
                        try? fm.copyItem(at: item, to: dest.appendingPathComponent(name))
                    }
                }
            }
        } catch {
            log("backup warning key=\(key.compositeKey): \(error.localizedDescription)")
        }
    }

    private static func simpleGlobMatch(pattern: String, text: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: pattern)
            .replacingOccurrences(of: "\\*", with: ".*")
            .replacingOccurrences(of: "\\?", with: ".")
        return text.range(of: "^\(escaped)$", options: .regularExpression) != nil
    }

    // MARK: Per-game sync actions

    func check(entry: LibraryEntry) async {
        let key = Self.gameKey(for: entry)
        let target = resolveTarget(for: entry)
        updateGame(key.compositeKey) { $0.target = target; $0.phase = .checking; $0.note = nil }
        guard await ensureStarted(), isPaired else {
            updateGame(key.compositeKey) { $0.phase = .idle }
            return
        }
        guard !busyGames.contains(key.compositeKey) else { return }
        busyGames.insert(key.compositeKey)
        defer { busyGames.remove(key.compositeKey) }

        do {
            let remote = try await client.getSaveInfo(store: key.store, gameID: key.gameID)
            let local: IrohLocalFingerprint? = if let target {
                try? await client.fingerprintDir(localDir: target.saveDir, globs: target.includeGlobs)
            } else { nil }
            let baseline = baselines[key.compositeKey]?.contentSHA256
            let verdict = IrohSyncVerdict.decide(
                localHash: local?.contentSHA256,
                remoteHash: remote.hasSaves ? remote.contentSHA256 : nil,
                baselineHash: baseline
            )
            updateGame(key.compositeKey) {
                $0.target = target
                $0.local = local
                $0.remote = remote
                $0.verdict = verdict
                $0.phase = .ready
            }
            recordActivity(title: entry.title, key: key.compositeKey, detail: verdict.label, verdict: verdict)
        } catch {
            updateGame(key.compositeKey) { $0.phase = .failed(error.localizedDescription) }
            log("check failed key=\(key.compositeKey): \(error.localizedDescription)")
        }
    }

    @discardableResult
    func pull(entry: LibraryEntry) async -> Bool {
        let key = Self.gameKey(for: entry)
        guard await ensureStarted(), isPaired else {
            updateGame(key.compositeKey) { $0.phase = .failed(IrohSyncError.notPaired.localizedDescription) }
            return false
        }
        guard let target = resolveTarget(for: entry) else {
            updateGame(key.compositeKey) { $0.phase = .failed(IrohSyncError.noSaveFolder.localizedDescription) }
            return false
        }
        guard !busyGames.contains(key.compositeKey) else { return false }
        busyGames.insert(key.compositeKey)
        defer { busyGames.remove(key.compositeKey) }

        updateGame(key.compositeKey) { $0.target = target; $0.phase = .pulling; $0.note = nil }
        do {
            backupLocalSaves(target: target, key: key)
            let result = try await client.pullSave(store: key.store, gameID: key.gameID, localDir: target.saveDir)
            let local = try await client.fingerprintDir(localDir: target.saveDir, globs: target.includeGlobs)
            let remote = try await client.getSaveInfo(store: key.store, gameID: key.gameID)
            if let sha = result.manifest?.contentSHA256 ?? local.contentSHA256 {
                baselines[key.compositeKey] = IrohSyncBaseline(
                    contentSHA256: sha,
                    archiveHash: result.manifest?.archiveHash,
                    syncedAt: Date()
                )
                persistBaselines()
            }
            updateGame(key.compositeKey) {
                $0.local = local
                $0.remote = remote
                $0.verdict = IrohSyncVerdict.decide(
                    localHash: local.contentSHA256,
                    remoteHash: remote.hasSaves ? remote.contentSHA256 : nil,
                    baselineHash: baselines[key.compositeKey]?.contentSHA256
                )
                $0.phase = .ready
                $0.note = result.extractedFiles > 0 ? "Pulled \(result.extractedFiles) file(s)." : "No peer saves to pull."
            }
            recordActivity(
                title: entry.title,
                key: key.compositeKey,
                detail: result.extractedFiles > 0 ? "Pulled \(result.extractedFiles) file(s)" : "Checked (no peer saves)",
                verdict: gameStates[key.compositeKey]?.verdict
            )
            log("pulled key=\(key.compositeKey) files=\(result.extractedFiles)")
            return true
        } catch {
            updateGame(key.compositeKey) { $0.phase = .failed(error.localizedDescription) }
            log("pull failed key=\(key.compositeKey): \(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    func push(entry: LibraryEntry) async -> Bool {
        let key = Self.gameKey(for: entry)
        guard await ensureStarted(), isPaired else {
            updateGame(key.compositeKey) { $0.phase = .failed(IrohSyncError.notPaired.localizedDescription) }
            return false
        }
        guard let target = resolveTarget(for: entry) else {
            updateGame(key.compositeKey) { $0.phase = .failed(IrohSyncError.noSaveFolder.localizedDescription) }
            return false
        }
        guard !busyGames.contains(key.compositeKey) else { return false }
        busyGames.insert(key.compositeKey)
        defer { busyGames.remove(key.compositeKey) }

        updateGame(key.compositeKey) { $0.target = target; $0.phase = .pushing; $0.note = nil }
        do {
            let result = try await client.pushSave(
                store: key.store,
                gameID: key.gameID,
                localDir: target.saveDir,
                deviceID: IrohSyncSetting.shared.deviceName,
                globs: target.includeGlobs
            )
            let local = try await client.fingerprintDir(localDir: target.saveDir, globs: target.includeGlobs)
            let remote = try await client.getSaveInfo(store: key.store, gameID: key.gameID)
            baselines[key.compositeKey] = IrohSyncBaseline(
                contentSHA256: result.manifest.contentSHA256,
                archiveHash: result.manifest.archiveHash,
                syncedAt: Date()
            )
            persistBaselines()
            status = try? await client.status()
            updateGame(key.compositeKey) {
                $0.local = local
                $0.remote = remote
                $0.verdict = .inSync
                $0.phase = .ready
                $0.note = "Pushed \(result.manifest.fileCount) file(s)."
            }
            recordActivity(
                title: entry.title,
                key: key.compositeKey,
                detail: "Pushed \(result.manifest.fileCount) file(s)",
                verdict: .inSync
            )
            log("pushed key=\(key.compositeKey) files=\(result.manifest.fileCount) bytes=\(result.manifest.totalBytes)")
            return true
        } catch {
            updateGame(key.compositeKey) { $0.phase = .failed(error.localizedDescription) }
            log("push failed key=\(key.compositeKey): \(error.localizedDescription)")
            return false
        }
    }

    func listHistory(for entry: LibraryEntry) async throws -> [IrohSaveManifest] {
        guard await ensureStarted(), isPaired else { throw IrohSyncError.notPaired }
        let key = Self.gameKey(for: entry)
        return try await client.listHistory(store: key.store, gameID: key.gameID)
    }

    func restore(entry: LibraryEntry, archiveHash: String) async throws -> IrohPullResult {
        guard await ensureStarted(), isPaired else { throw IrohSyncError.notPaired }
        guard let target = resolveTarget(for: entry) else { throw IrohSyncError.noSaveFolder }
        let key = Self.gameKey(for: entry)
        backupLocalSaves(target: target, key: key)
        let res = try await client.restoreSave(
            store: key.store,
            gameID: key.gameID,
            archiveHash: archiveHash,
            localDir: target.saveDir
        )
        if let sha = res.manifest?.contentSHA256 {
            baselines[key.compositeKey] = IrohSyncBaseline(
                contentSHA256: sha,
                archiveHash: res.manifest?.archiveHash,
                syncedAt: Date()
            )
            persistBaselines()
        }
        await check(entry: entry)
        recordActivity(
            title: entry.title,
            key: key.compositeKey,
            detail: "Restored \(res.extractedFiles) file(s)",
            verdict: gameStates[key.compositeKey]?.verdict
        )
        log("restored key=\(key.compositeKey) hash=\(archiveHash.prefix(12)) files=\(res.extractedFiles)")
        return res
    }

    // MARK: Game launch & stop lifecycle hooks

    /// Automatically pulls strictly newer peer saves before launch when enabled.
    /// Never overwrites on conflict (leaves the choice to the player in Game details).
    func prepareLaunch(for entry: LibraryEntry) async {
        guard IrohSyncSetting.shared.on, IrohSyncSetting.shared.autoPull, entry.desktop != true else { return }
        guard await ensureStarted(), isPaired else { return }
        guard resolveTarget(for: entry) != nil else { return }
        await check(entry: entry)
        let verdict = state(for: entry).verdict
        if verdict == .remoteOnly || verdict == .remoteNewer {
            _ = await pull(entry: entry)
        }
    }

    /// Refreshes sync state when a game session finishes; auto-pushes strictly newer local saves when enabled.
    func sessionEnded(for entry: LibraryEntry?) {
        guard let entry, IrohSyncSetting.shared.on, entry.desktop != true else { return }
        Task { @MainActor in
            guard await ensureStarted(), isPaired else { return }
            guard resolveTarget(for: entry) != nil else { return }
            await check(entry: entry)
            let verdict = state(for: entry).verdict
            if IrohSyncSetting.shared.autoPush, (verdict == .localOnly || verdict == .localNewer) {
                _ = await push(entry: entry)
            }
        }
    }
}
