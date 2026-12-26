#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Host check for the Steam library's delta refresh; never contacts Steam.

Builds the production session, fetcher and refresh code (SteamSession,
SteamLibraryFetcher, and the refresh, cache and sign-in functions of
SteamOwnedLibrary) against a Steam server in the same process, and changes the
account at random between refreshes. After each one, the list the delta refresh
publishes must equal the list a new installation reads in full, byte for byte.
Then: answers that cannot be trusted, damaged and foreign caches, sign-out
during a refresh, and a connection dropped at every answer.
"""
from pathlib import Path
import os
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')


def block(text, header):
    start = text.index(header)
    end = text.index('{', start) + 1
    depth = 1
    while depth:
        depth += (text[end] == '{') - (text[end] == '}')
        end += 1
    return text[start:end]


owned = (app / 'SteamOwnedLibrary.swift').read_text()
records = 'import Foundation\n' + owned[owned.index('struct SteamOwnedGame:'):owned.index('// MARK: - Playtime')]
functions = '\n'.join(block(owned, h).replace('private ', '', 1) for h in [
    '    private struct Cache:', '    private func signInChanged()', '    private func loadCaches()',
    '    private func clearCaches()', '    func refreshLibrary(interactive:', '    private static var indexSignature:',
    '    private func usableIndex(', '    private func writeCache()'])
library = '''import Foundation
struct SteamPlaytime: Codable {}
@MainActor final class SteamOwnedLibrary {
    static var enabled = true, dlcEnabled = true, deltaRefresh = true
    nonisolated static let dlcOwnDepots = true
    static var folder = URL(fileURLWithPath: CommandLine.arguments[1])
    static var supportFolder: URL { folder }
    static var cacheURL: URL { folder.appendingPathComponent("steam-library.json") }
    static var playtimeURL: URL { folder.appendingPathComponent("steam-playtime.json") }
    static var freeAppsURL: URL { folder.appendingPathComponent("steam-free-apps.json") }
    static func accountCacheURL(_ key: String) -> URL { folder.appendingPathComponent("steam-accounts", isDirectory: true).appendingPathComponent(key + ".json") }
    static func accountKey(_ name: String?) -> String? { name }
    var signedIn = true, refreshing = false, inSession = false
    var accountGeneration = 0
    var lastLibraryRefreshAttempt: Date?, cachedAccount: String?, libraryUpdated: Date?, lastPull: Date?, libraryUnreachable: Date?
    var libraryIndex: Data?
    var owned: [SteamOwnedGame] = [], playtime: [Int: SteamPlaytime] = [:], downloads: [Int: Int] = [:]
    let session = SteamSession()
    lazy var fetcher = SteamLibraryFetcher(session: session)
    var lastError: Error?
    func pause(_ id: Int) {}
    func refreshPlaytime() async {}
    func reloadOtherAccounts() {}
    func cloudAccountChanged() {}
    func accountSwitched() {}
    func freeApps() -> [UInt32] { [] }
    static func readCache(_ url: URL) -> Cache? { nil }
    func handleSessionError(_ error: Error, context: String, report: Bool = true) { lastError = error }
''' + functions + '\n}\n'

fetcher = (app / 'SwiftSteam/Library/SteamLibraryFetcher.swift').read_text()
# The one check where Steam never answers shortens this wait.
assert fetcher.count('timeout: metaDataOnly ? 15 : 30') == 1
fetcher = fetcher.replace('timeout: metaDataOnly ? 15 : 30', 'timeout: metaDataOnly ? Steam.metadataTimeout : 30')

stubs = r'''
import Foundation
enum SteamLog { static func trace(_ m: @autoclosure () -> String) {}; static func event(_ m: String) {} }
enum SteamDevice { static let name = "host" }
enum SteamAccounts { static let enabled = false }
enum SteamSignIn {
    nonisolated(unsafe) static var accountName: String? = "one"
    static var isSignedIn: Bool { accountName != nil }
    static func credentialsForDock() -> (accountName: String, refreshToken: String)? { accountName.map { ($0, "token") } }
    static func flag(_ key: String, default fallback: Bool = true) -> Bool { fallback }
}
enum MadeiraConfig {
    nonisolated(unsafe) static var values: [String: String] = ["env.MADEIRA_STEAM_LANGUAGE": "english"]
    static func get(_ key: String) -> String? { values[key] }
    static func set(_ key: String, _ value: String?) { values[key] = value }
    static func flag(_ key: String, fallback: Bool = true) -> Bool { fallback }
}
enum DockOffline { static func clear() {} }
enum SteamInstallFiles { static func safeFolderName(_ value: String) -> String { value } }
enum ContentDecryptor { static let maximumChunkBytes = 64 * 1024 * 1024 }
actor CMServerList {}

/// The server: one account's licenses, and Steam's packages and apps.
final class Steam: @unchecked Sendable {
    struct App {
        var kind = "Game", name = "", parent: UInt32 = 0, lists: [UInt32] = [], depotDLC: UInt32 = 0
        var build = 1, windows = true, change: UInt32 = 1
        /// Without its access token Steam leaves the depots out.
        var gated = false, token = true
    }
    struct Package { var apps: [UInt32]; var change: UInt32 = 1; var token = true }
    enum Metadata: CaseIterable { case answers, sendsEverything, answersNothing, leavesOneOut, repeatsOne, addsOne, isGarbage, neverAnswers }

    static let shared = Steam()
    nonisolated(unsafe) static var metadataTimeout: TimeInterval = 15
    private let lock = NSLock()
    var licenses: [UInt32] = [], packages: [UInt32: Package] = [:], apps: [UInt32: App] = [:]
    var metadata = Metadata.answers, onlyForApps = false
    /// Left out of the next answer with product info.
    var omitApp: UInt32 = 0, omitPackage: UInt32 = 0
    /// The product-info answer or answer part, counted from 1, that closes the connection instead.
    var dropAt = 0
    /// Runs on the main actor after the answer (part) `hookAt`.
    var hookAt = 0, hook: (@MainActor () -> Void)?
    var fullApps: [UInt32] = [], fullPackages: [UInt32] = [], metadataIDs = 0, answers = 0, logons = 0

    func reset() { fullApps = []; fullPackages = []; metadataIDs = 0; answers = 0; logons = 0 }

    private func text(_ id: UInt32, _ app: App) -> Data {
        var s = "\"appinfo\"\n{\n\"common\" { \"name\" \"\(app.name)\" \"type\" \"\(app.kind)\" \"oslist\" \"\(app.windows ? "windows" : "macos")\""
        if app.parent != 0 { s += " \"parent\" \"\(app.parent)\"" }
        s += " \"supported_languages\" { \"english\" { \"supported\" \"true\" } \"german\" { \"supported\" \"true\" } } }\n"
        if !app.lists.isEmpty { s += "\"extended\" { \"listofdlc\" \"\(app.lists.map(String.init).joined(separator: ","))\" }\n" }
        s += "\"config\" { \"installdir\" \"Folder \(id)\" \"launch\" { \"0\" { \"executable\" \"bin\\\\game.exe\" \"arguments\" \"-a \\\"b c\\\"\" } } }\n"
        if app.kind != "DLC", !app.gated || app.token {
            func depot(_ n: UInt32, _ extra: String, _ config: String = "") -> String {
                let number = id * 10 + n, size = n * 100, download = n * 10 + UInt32(app.build)
                return "\"\(number)\" { \"config\" { \"oslist\" \"windows\" \(config) } \(extra) \"manifests\" { \"public\" { \"gid\" \"\(app.build)\" \"size\" \"\(size)\" \"download\" \"\(download)\" } } }\n"
            }
            s += "\"depots\" {\n" + depot(1, "") + depot(2, "", "\"language\" \"german\"") + depot(3, "", "\"language\" \"english\"")
            if app.depotDLC != 0 { s += depot(4, "\"dlcappid\" \"\(app.depotDLC)\"") }
            s += "\"branches\" { \"public\" { \"buildid\" \"\(app.build)\" } } }\n"
        }
        return Data((s + "}\n\0").utf8)
    }

    private func reply(_ type: EMsg, _ job: UInt64, _ body: Data) -> Data {
        var header = CMsgProtoBufHeader()
        header.steamid = 76561197960265729; header.clientSessionid = 7; header.eresult = 1
        if job != .max { header.jobidTarget = job }
        return SteamMessageCodec.encode(eMsg: type, header: header, body: body)
    }

    /// The answers to one message; nil closes the connection at that point.
    func answers(to data: Data) -> [Data?] {
        lock.lock(); defer { lock.unlock() }
        guard let message = try? SteamMessageCodec.decode(data) else { return [] }
        let job = message.header.jobidSource
        switch message.rawEMsg {
        case EMsg.clientLogon.rawValue:
            logons += 1
            var logon = ProtobufEncoder(); logon.writeInt32(fieldNumber: 1, value: 1); logon.writeInt32(fieldNumber: 2, value: 30)
            var list = ProtobufEncoder(); list.writeInt32(fieldNumber: 1, value: 1)
            for id in licenses { var l = ProtobufEncoder(); l.writeUInt32(fieldNumber: 1, value: id); list.writeSubmessage(fieldNumber: 2, value: l.data) }
            return [reply(.clientLogonResponse, .max, logon.data), reply(.clientLicenseList, .max, list.data)]
        case EMsg.clientPICSAccessTokenRequest.rawValue:
            var request = ProtobufDecoder(message.body), out = ProtobufEncoder()
            while let tag = try? request.readTag() {
                let id = UInt32((try? request.readVarint()) ?? 0), package = tag.fieldNumber == 1
                if package ? packages[id]?.token ?? false : apps[id]?.token ?? false {
                    var token = ProtobufEncoder(); token.writeUInt32(fieldNumber: 1, value: id); token.writeUInt64(fieldNumber: 2, value: UInt64(id) + 5)
                    out.writeSubmessage(fieldNumber: package ? 1 : 3, value: token.data)
                } else { out.writeUInt32(fieldNumber: package ? 2 : 4, value: id) }
            }
            return counted([reply(.clientPICSAccessTokenResponse, job, out.data)])
        case EMsg.clientPICSProductInfoRequest.rawValue:
            return counted(productInfo(message.body).map { reply(.clientPICSProductInfoResponse, job, $0) })
        default: return []
        }
    }

    private func counted(_ parts: [Data]) -> [Data?] {
        var out: [Data?] = []
        for part in parts {
            answers += 1
            if answers == dropAt { return out + [nil] }
            out.append(part)
        }
        return out
    }

    private func productInfo(_ body: Data) -> [Data] {
        var request = ProtobufDecoder(body), wanted: [(package: Bool, id: UInt32, token: Bool)] = [], only = false
        while let tag = try? request.readTag() {
            if tag.fieldNumber == 3 { only = (try? request.readVarint()) == 1; continue }
            guard let bytes = try? request.readBytes() else { break }
            var entry = ProtobufDecoder(bytes), id: UInt32 = 0, token: UInt64 = 0
            while let field = try? entry.readTag() {
                let value = (try? entry.readVarint()) ?? 0
                if field.fieldNumber == 1 { id = UInt32(value) } else { token = value }
            }
            wanted.append((tag.fieldNumber == 1, id, token == UInt64(id) + 5))
        }
        let metadata = onlyForApps && wanted.first?.package == true ? .answers : self.metadata
        if only {
            metadataIDs += wanted.count
            switch metadata {
            case .answers, .sendsEverything: break
            case .answersNothing: return [Data()]
            case .leavesOneOut: wanted.removeLast()
            case .repeatsOne: wanted.append(wanted[0])
            case .addsOne: wanted.append((wanted[0].package, 4_000_000, false))
            case .isGarbage: return [Data([0x0a, 0x7f, 0x01])]
            case .neverAnswers: return []
            }
        }
        var parts: [Data] = [], part = ProtobufEncoder()
        for (count, (package, id, token)) in wanted.enumerated() {
            if count > 0, count % 20 == 0 { parts.append(part.data); part = ProtobufEncoder() }
            if !only { if package { fullPackages.append(id) } else { fullApps.append(id) } }
            if !only, id == (package ? omitPackage : omitApp) { if package { omitPackage = 0 } else { omitApp = 0 }; continue }
            var out = ProtobufEncoder(); out.writeUInt32(fieldNumber: 1, value: id)
            let full = !only || metadata == .sendsEverything
            if package {
                guard let known = packages[id] else { part.writeUInt32(fieldNumber: 4, value: id); continue }
                out.writeUInt32(fieldNumber: 2, value: known.change)
                if !token { out.writeBool(fieldNumber: 3, value: true) }
                var bytes = Data("\0appids\0".utf8)
                for (n, app) in known.apps.enumerated() {
                    bytes.append(contentsOf: "\u{2}\(n)\0".utf8)
                    withUnsafeBytes(of: app.littleEndian) { bytes.append(contentsOf: $0) }
                }
                bytes.append(contentsOf: "\u{8}\u{8}".utf8)
                if full, token { out.writeBytes(fieldNumber: 5, value: bytes) }
                part.writeSubmessage(fieldNumber: 3, value: out.data)
            } else {
                guard let known = apps[id] else { part.writeUInt32(fieldNumber: 2, value: id); continue }
                out.writeUInt32(fieldNumber: 2, value: known.change)
                // Steam's flag is not relied on alone: a gated app of even ID does not carry it.
                if known.gated, !token, id % 2 == 1 { out.writeBool(fieldNumber: 3, value: true) }
                if full { out.writeBytes(fieldNumber: 5, value: text(id, known)) }
                part.writeSubmessage(fieldNumber: 1, value: out.data)
            }
        }
        parts.append(part.data)
        return parts.enumerated().map { $0 < parts.count - 1 ? $1 + Data([0x30, 0x01]) : $1 }
    }
}

/// Stand-in for the WebSocket: answers come from Steam.shared at once.
actor SteamConnection {
    private var handler: ((Data) -> Void)?, down: ((Error?) -> Void)?, up = false
    var isConnected: Bool { up }
    func setMessageHandler(_ h: @escaping (Data) -> Void) { handler = h }
    func setDisconnectHandler(_ h: @escaping (Error?) -> Void) { down = h }
    func connect() async throws { up = true }
    func reconnect() async throws { up = true }
    func disconnect() { up = false }
    func send(_ data: Data) async throws {
        guard up else { throw SteamError.disconnected }
        for answer in Steam.shared.answers(to: data) where up {
            if let answer { handler?(answer) } else { up = false; down?(SteamError.disconnected) }
        }
        if let hook = Steam.shared.hook, Steam.shared.answers >= Steam.shared.hookAt {
            Steam.shared.hook = nil
            Task { @MainActor in hook() }
        }
    }
}
'''

checks = r'''
import Foundation
setbuf(stdout, nil)
var failures = 0
func require(_ condition: Bool, _ label: String) {
    if condition { print("PASS: " + label) } else { print("FAIL: " + label); failures += 1 }
}
struct Random: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 { state ^= state << 13; state ^= state >> 7; state ^= state << 17; return state }
}
var random = Random(state: 0x9E3779B97F4A7C15)
let steam = Steam.shared
let base = URL(fileURLWithPath: CommandLine.arguments[1])

func encoded(_ games: [SteamOwnedGame]) -> Data {
    let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
    return try! encoder.encode(games)
}

@MainActor func launch(_ folder: String = "delta") -> SteamOwnedLibrary {
    SteamOwnedLibrary.folder = base.appendingPathComponent(folder)
    let library = SteamOwnedLibrary()
    library.signedIn = SteamSignIn.isSignedIn
    library.loadCaches()
    return library
}

/// What a new installation, reading everything, lists for this account now.
@MainActor func everything() async -> Data {
    let delta = SteamOwnedLibrary.folder, enabled = SteamOwnedLibrary.deltaRefresh
    let metadata = steam.metadata, drop = steam.dropAt
    steam.metadata = .answers; steam.dropAt = 0
    SteamOwnedLibrary.deltaRefresh = false
    let fresh = launch("full")
    fresh.owned = []; fresh.libraryIndex = nil
    await fresh.refreshLibrary(interactive: false)
    precondition(fresh.lastError == nil, "the full read failed: \(fresh.lastError!)")
    fresh.session.disconnect()
    SteamOwnedLibrary.folder = delta; SteamOwnedLibrary.deltaRefresh = enabled
    steam.metadata = metadata; steam.dropAt = drop
    steam.reset()
    return encoded(fresh.owned)
}

func fill(_ games: UInt32) {
    steam.apps = [:]; steam.packages = [:]
    for n in 0..<games {
        let id = 100 + n * 3
        steam.apps[id] = .init(name: "Game \(n % 40)", lists: n % 4 == 0 ? [id + 1, id + 2] : [], depotDLC: n % 5 == 0 ? id + 1 : 0, gated: n % 3 == 1)
        steam.apps[id + 1] = .init(kind: "DLC", name: "Pack \(n)", parent: n % 3 == 0 ? id : 0)
        steam.packages[1000 + n] = .init(apps: n % 2 == 0 ? [id, id + 1] : [id])
        if n % 2 == 1 { steam.packages[3000 + n] = .init(apps: [id + 1]) }
    }
    steam.licenses = steam.packages.keys.sorted()
}

/// One thing that can happen between two refreshes.
func change() -> String {
    let id = steam.apps.keys.sorted().randomElement(using: &random)!, package = steam.packages.keys.sorted().randomElement(using: &random)!
    let other = steam.apps.keys.sorted().randomElement(using: &random)!
    func edit(_ body: (inout Steam.App) -> Void) { body(&steam.apps[id]!); if steam.apps[id]!.change != 0 { steam.apps[id]!.change += 1 } }
    let kind = Int(random.next() % 18)
    switch kind {
    case 0: edit { $0.name = "Renamed \(random.next() % 50)" }
    case 1, 2: edit { $0.build += 1 }
    case 3: edit { $0.kind = ["Game", "DLC", "Tool", "demo"].randomElement(using: &random)! }
    case 4: edit { $0.parent = other }
    case 5: edit { $0.lists = [other] }
    case 6: edit { $0.depotDLC = other }
    case 7: edit { $0.windows.toggle() }
    case 8:   // bought: a new app in a new package
        let new = 50_000 + UInt32(random.next() % 1_000_000)
        steam.apps[new] = .init(kind: Bool.random(using: &random) ? "Game" : "DLC", name: "New \(new)", parent: other)
        steam.packages[new] = .init(apps: [new]); steam.licenses.append(new)
    case 9: steam.licenses.removeAll { $0 == package }                                       // refunded
    case 10: if !steam.licenses.contains(package) { steam.licenses.append(package) }         // back again
    case 11: steam.licenses.append(package)                                                 // also shared by the family
    case 12:  // moved between packages
        guard let app = steam.packages[package]!.apps.popLast() else { return "moved nothing" }
        steam.packages[package]!.change += 1
        let target = steam.packages.keys.sorted().randomElement(using: &random)!
        steam.packages[target]!.apps.append(app); steam.packages[target]!.change += 1
    case 13: edit { $0.gated = true }
    case 14: steam.apps[id]!.token.toggle()                                                  // no new change number
    case 15: steam.apps[id]!.change = steam.apps[id]!.change == 0 ? 9 : 0; steam.apps[id]!.build += 1
    case 16: steam.packages[package]!.change = 0; steam.packages[package]!.apps.append(other)
    default: steam.packages[package]!.token.toggle()
    }
    return "change \(kind)"
}

@MainActor func randomAccounts() async {
    var saved = 0, asked = 0, rounds = 0, wrong = 0
    for account in 0..<4 {
        fill(24)
        SteamSignIn.accountName = "random \(account)"
        MadeiraConfig.values = ["env.MADEIRA_STEAM_LANGUAGE": "english"]
        SteamOwnedLibrary.dlcEnabled = true
        UserDefaults.standard.register(defaults: ["steam-game-languages": [String: String]()])
        var library = launch()
        for round in 0..<40 {
            var done: [String] = []
            for _ in 0..<Int(random.next() % 5) { done.append(change()) }
            switch random.next() % 30 {
            case 0: MadeiraConfig.set("env.MADEIRA_STEAM_LANGUAGE", Bool.random(using: &random) ? "german" : "english"); done.append("language")
            case 1, 2: UserDefaults.standard.register(defaults: ["steam-game-languages": ["\(100 + 3 * (random.next() % 24))": "german"]]); done.append("game language")
            case 3: SteamOwnedLibrary.dlcEnabled.toggle(); done.append("DLC switch")
            default: break
            }
            let expected = await everything()
            if round % 3 == 0 { library.session.disconnect(); library = launch() }
            library.session.disconnect()   // the license list comes with a logon
            await library.refreshLibrary(interactive: false)
            rounds += 1; saved += steam.metadataIDs; asked += steam.fullApps.count + steam.fullPackages.count
            if library.lastError != nil || encoded(library.owned) != expected {
                wrong += 1
                if wrong < 4 { print("  account \(account) round \(round) differs after \(done) error=\(String(describing: library.lastError))") }
            }
        }
        library.session.disconnect()
    }
    require(wrong == 0, "\(rounds) refreshes after random changes list exactly what a full read lists (\(wrong) differ)")
    require(asked * 4 < saved, "and read product info for few of the entries (\(asked) read, \(saved) compared)")
}

@MainActor func checks() async throws {
    await randomAccounts()

    // A quiet account: nothing is read again, also after a relaunch.
    fill(60)
    SteamSignIn.accountName = "one"
    MadeiraConfig.values = ["env.MADEIRA_STEAM_LANGUAGE": "english"]
    SteamOwnedLibrary.dlcEnabled = true
    UserDefaults.standard.register(defaults: ["steam-game-languages": [String: String]()])
    var expected = await everything()
    var library = launch()
    func next(_ name: String, reads full: Bool, interactive: Bool = false) async {
        library.session.disconnect()
        library.lastError = nil
        await library.refreshLibrary(interactive: interactive)
        let all = steam.fullApps.count == steam.apps.count && steam.fullPackages.count == Set(steam.licenses).count
        let none = steam.fullApps.isEmpty && steam.fullPackages.isEmpty
        require(library.lastError == nil && encoded(library.owned) == expected && (full ? all : none),
                "\(name): \(full ? "everything" : "nothing") is read, and the list is right (\(steam.fullApps.count) apps, \(steam.fullPackages.count) packages)")
        steam.reset()
    }
    require(library.owned.isEmpty && library.libraryIndex == nil, "another account's cache is not used")
    await next("first refresh", reads: true)
    await next("second refresh", reads: false)
    library = launch()
    await next("after a relaunch", reads: false)

    // A DLC bought, renamed and refunded: its game's own change number stays.
    let game: UInt32 = 103 + 9   // lists no DLC; the DLC names it as its parent
    steam.apps[90_001] = .init(kind: "DLC", name: "Bought", parent: game); steam.packages[90_001] = .init(apps: [90_001]); steam.licenses.append(90_001)
    for name in ["bought", "renamed", "refunded"] {
        if name == "renamed" { steam.apps[90_001]!.name = "Other name"; steam.apps[90_001]!.change += 1 }
        if name == "refunded" { steam.licenses.removeLast() }
        expected = await everything()
        library.session.disconnect(); await library.refreshLibrary(interactive: false)
        require(encoded(library.owned) == expected && Set(steam.fullApps).isSubset(of: [90_001, game]), "DLC \(name): only it and its game are read (\(steam.fullApps))")
    }
    steam.apps[90_001] = nil; steam.packages[90_001] = nil
    expected = await everything()

    // An app shown in full only with an access token, which the account gains or loses.
    steam.apps[112]!.gated = true   // an even ID: its answers do not say that parts are missing
    steam.apps[112]!.change += 1
    library.session.disconnect(); await library.refreshLibrary(interactive: false)
    for has in [false, true] {
        steam.apps[112]!.token = has
        expected = await everything()
        library.session.disconnect(); await library.refreshLibrary(interactive: false)
        require(encoded(library.owned) == expected && steam.fullApps == [112], "access token \(has ? "gained" : "lost"): the app is read again (\(steam.fullApps))")
        steam.reset()
    }

    // Answers that cannot be trusted: everything is read, then and at the next refresh.
    for (count, mode) in Steam.Metadata.allCases.enumerated() where mode != .answers {
        steam.metadata = mode
        steam.onlyForApps = count % 2 == 0
        Steam.metadataTimeout = mode == .neverAnswers ? 0.2 : 15
        await next("change numbers, server \(mode)", reads: true)
        steam.metadata = .answers
        Steam.metadataTimeout = 15
        await next("  next refresh", reads: true)
        await next("  the one after", reads: false)
    }

    for package in [false, true] {
        if package { steam.packages[1000]!.change += 1 } else { steam.apps[100]!.build += 1; steam.apps[100]!.change += 1 }
        expected = await everything()
        if package { steam.omitPackage = 1000 } else { steam.omitApp = 100 }
        library.session.disconnect(); await library.refreshLibrary(interactive: false)
        require(encoded(library.owned) == expected && steam.fullApps.count >= steam.apps.count && library.libraryIndex == nil,
                "a changed \(package ? "package" : "app") missing from Steam's answer: everything is read")
        steam.reset()
        await next("  the next refresh", reads: true)
    }

    // Ways back to a full read.
    SteamOwnedLibrary.deltaRefresh = false
    await next("switched off", reads: true)
    SteamOwnedLibrary.deltaRefresh = true
    await next("switched on again", reads: false)
    await next("pull to refresh", reads: false, interactive: true)
    await next("second pull right after", reads: true, interactive: true)
    library.lastPull = Date(timeIntervalSinceNow: -121)
    await next("a later pull", reads: false, interactive: true)
    for (name, date) in [("a week after the last full read", Date(timeIntervalSinceNow: -7 * 86400 - 1)), ("clock set back", Date(timeIntervalSinceNow: 3600))] {
        var index = SteamLibraryIndex(encoded: library.libraryIndex!)!
        index.full = date; library.libraryIndex = index.encoded()
        await next(name, reads: true)
        await next("  the next refresh", reads: false)
    }

    // Damaged, older and foreign caches.
    let file = SteamOwnedLibrary.cacheURL, good = try Data(contentsOf: file)
    func rewrite(_ body: (inout [String: Any]) -> Void) throws {
        var object = try JSONSerialization.jsonObject(with: good) as! [String: Any]
        body(&object); try JSONSerialization.data(withJSONObject: object).write(to: file)
        library = launch()
    }
    try rewrite { $0["index"] = nil }
    require(encoded(library.owned) == expected, "a cache of an older version still shows its list")
    await next("cache without an index", reads: true)
    try rewrite { $0["index"] = Data("damaged".utf8).base64EncodedString() }
    await next("damaged index", reads: true)
    try rewrite { var data = Data(base64Encoded: $0["index"] as! String)!; data.removeLast(data.count / 2); $0["index"] = data.base64EncodedString() }
    await next("index cut short", reads: true)
    try good.prefix(good.count / 2).write(to: file); library = launch()
    await next("cache cut short", reads: true)
    var foreign = SteamLibraryIndex(encoded: library.libraryIndex!)!
    foreign.signature = "0|" + foreign.signature
    try rewrite { $0["index"] = foreign.encoded()!.base64EncodedString() }
    await next("index of another version of Madeira", reads: true)

    // Sign-out and another account.
    SteamSignIn.accountName = nil; library.signInChanged()
    require(library.owned.isEmpty && library.libraryIndex == nil && !FileManager.default.fileExists(atPath: file.path), "sign-out clears the list and the index")
    SteamSignIn.accountName = "one"; library = launch()
    await next("signed in again", reads: true)
    var moments = 0, left = 0, missing = 0
    for again in [false, true] {
        for at in 1...100 {
            SteamSignIn.accountName = "one"; library = launch()
            await library.refreshLibrary(interactive: false)
            library.session.disconnect(); steam.reset()
            let running = library
            steam.hookAt = at
            steam.hook = {
                SteamSignIn.accountName = nil; running.signInChanged()
                if again { SteamSignIn.accountName = "two"; running.signInChanged() }
            }
            await running.refreshLibrary(interactive: false)
            if steam.hook != nil { steam.hook = nil; running.session.disconnect(); break }
            moments += 1
            for _ in 0..<2000 where again && running.owned.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
            if again, encoded(running.owned) != expected || running.cachedAccount != "two" { missing += 1 }
            if !again, !running.owned.isEmpty || running.libraryIndex != nil || FileManager.default.fileExists(atPath: file.path) { left += 1 }
            running.session.disconnect(); steam.reset()
        }
    }
    require(left == 0 && moments > 8, "sign-out at any of \(moments) moments of a refresh leaves nothing behind (\(left) wrong)")
    require(missing == 0, "another account signed in at any of them gets its own list (\(missing) wrong)")
    SteamSignIn.accountName = "one"; fill(30)

    // The connection drops at each answer in turn, of a delta refresh and of a full one.
    for full in [false, true] {
        var dropped = 0, wrong = 0
        for at in 1...200 {
            library = launch()
            if full { library.owned = []; library.libraryIndex = nil }
            steam.apps[100]!.build += 1; steam.apps[100]!.change += 1
            expected = await everything()
            steam.dropAt = at
            await library.refreshLibrary(interactive: false)
            let hit = steam.answers >= at
            if library.lastError != nil || encoded(library.owned) != expected || (hit && steam.logons != 2) {
                wrong += 1
                print("  drop at \(at): error=\(String(describing: library.lastError)) same=\(encoded(library.owned) == expected) logons=\(steam.logons)")
            }
            steam.dropAt = 0; steam.reset(); library.session.disconnect()
            if !hit || wrong > 0 { break }   // without the fix every drop waits 30 seconds
            dropped += 1
        }
        require(wrong == 0 && dropped > 6, "a dropped connection at any of \(dropped) answers of a \(full ? "full" : "delta") refresh is made up for (\(wrong) wrong)")
    }
}

Task { @MainActor in
    try await checks()
    print(failures == 0 ? "PASS: all delta refresh checks" : "FAILURES: \(failures)")
    exit(failures == 0 ? 0 : 1)
}
RunLoop.main.run()
'''

with tempfile.TemporaryDirectory(prefix='madeira-steam-delta-') as tmp:
    tmp = Path(tmp)
    session = 'import Observation\n' + (app / 'SwiftSteam/Core/SteamSession.swift').read_text()
    generated = {'main.swift': checks, 'stubs.swift': stubs, 'records.swift': records, 'library.swift': library,
                 'fetcher.swift': fetcher, 'session.swift': session}
    for name, text in generated.items():
        (tmp / name).write_text(text)
    production = [app / p for p in [
        'SwiftSteam/Library/SteamAppInfo.swift', 'SwiftSteam/Proto/SteamProtoMessages.swift', 'SwiftSteam/Core/SteamError.swift',
        'SwiftSteam/Core/SteamProtocol.swift', 'SwiftSteam/Core/SteamMessageCodec.swift', 'SwiftSteam/Core/SteamCMSession.swift',
        'SwiftSteam/Core/LicenseListBox.swift', 'SwiftSteam/Content/SteamLANPeer.swift', 'SteamKeyValues.swift']]
    subprocess.run([SWIFTC, '-wmo', '-swift-version', '5', '-suppress-warnings', '-o', str(tmp / 'checks')] +
                   [str(tmp / name) for name in generated] + [str(p) for p in production], check=True)
    data = tmp / 'data'
    data.mkdir()
    result = subprocess.run([str(tmp / 'checks'), str(data)], env=dict(os.environ, SWIFT_BACKTRACE='enable=no'))
sys.exit(result.returncode)
